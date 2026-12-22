//! One import: a file or folder of the Mac copied into a computer, once
//! (`files-imported-from-your-mac`). The protocol is the one modelled in
//! `research/2026-12-10-files-imported-from-your-mac-tla/`, its steps in this order:
//!
//! 1. A journal of this import that says its stage is whole goes straight to the commit (5).
//! 2. The plan: the walk counts, under the bounds, what it would send.
//! 3. The stage: a fresh nonce, journaled before the first byte; the stage script started; the
//!    archive streamed into it by the walk, each file checked again as it is read.
//! 4. The journal: the stage's nonce and the summary of what was sent, flushed.
//! 5. The commit: the commit script renames the stage onto the destination, never replacing.
//!
//! What ends it: a journal that does not read ends it `unknown` (an earlier issue of it may have
//! asked the commit); a stage session lost or past its deadlines ends it `failed` (nothing was
//! placed); a commit the computer refused before its rename ends it `failed`; a commit session
//! lost ends it `unknown` (the rename may have run); the teardown's `stopping` ends it
//! `stopping`, and the engine issues it again. Every session has a whole bound, the stage's by
//! what the plan sends. Nothing of the source is ever run on the Mac.

const std = @import("std");
const io = @import("io");

pub const walk = @import("walk.zig");
pub const guest = @import("guest.zig");
pub const journal = @import("journal.zig");
pub const tar = @import("tar.zig");
pub const ignore = @import("ignore.zig");
pub const remotes = @import("remotes.zig");

const sys = io.sys;

pub const Spec = journal.Spec;
pub const Summary = walk.Summary;
pub const Limits = walk.Limits;
pub const Key = journal.Key;
pub const Guest = guest.Guest;
pub const SshGuest = guest.SshGuest;
pub const LocalGuest = guest.LocalGuest;

pub const Failure = enum { source_unreadable, destination_exists, too_large, source_changed, guest_disk_full, nothing_to_import, failed, unknown, stopping };

pub const Result = union(enum) {
    done: Summary,
    /// The summary of what the Mac sent, whenever a walk ran to its end.
    failed: struct { why: Failure, summary: ?Summary },
};

/// Whose global Git excludes the walk reads.
pub const ExcludesHome = union(enum) {
    /// `$HOME` and `$XDG_CONFIG_HOME` of the engine's process: the user's own.
    process,
    path: []const u8,
    none,
};

pub const Context = struct {
    spec: Spec,
    /// Names the journal and the guest's markers with the stage nonce; unique per import.
    key: Key,
    /// `{computer dir}/imports`, made private on first use.
    journal_dir: [:0]const u8,
    /// `SshGuest` in the driver, `LocalGuest` in tests.
    guest: Guest,
    /// The driver's teardown: ends the walk and kills the child.
    stopping: *const std.atomic.Value(bool),
    limits: Limits = .{},
    excludes_home: ExcludesHome = .process,
    /// The stage's session: until ssh first takes the stream, with nothing taken, and in all by
    /// what the plan says it sends.
    stage_deadlines: guest.StageDeadlines = .{},
    /// The commit's session: it takes no input, so the first wait lasts the whole of it, which
    /// holds the wait for the lock (30 s) and the flushes.
    commit_deadlines: guest.Deadlines = .{ .first_ms = 60_000, .total_ms = 60_000 },
    /// Points where a test acts on the tree while the walk runs.
    hooks: walk.Hooks = .{},
};

comptime {
    // The largest import the walk's bounds let through has a stage whose whole bound holds it.
    const largest = (guest.StageDeadlines{}).of((Limits{}).bytes, (Limits{}).entries);
    if (largest.total_ms == std.math.maxInt(u32)) @compileError("the largest import has no stage bound of its own");
}

fn failed(why: Failure, summary: ?Summary) Result {
    return .{ .failed = .{ .why = why, .summary = summary } };
}

fn walkFailure(err: walk.Error) Failure {
    return switch (err) {
        error.SourceUnreadable => .source_unreadable,
        error.TooLarge => .too_large,
        error.SourceChanged => .source_changed,
        error.NothingToImport => .nothing_to_import,
        error.Stopping => .stopping,
        error.OutOfMemory, error.WriteFailed => .failed,
    };
}

/// Runs one import to its end. One that stopped over one file of the Mac leaves why beside its
/// journal (`journal.writeNote`).
pub fn run(gpa: std.mem.Allocator, ctx: *const Context) Result {
    var why: walk.Why = .{};
    const result = runSaying(gpa, ctx, &why);
    switch (result) {
        .done => {},
        .failed => |f| switch (f.why) {
            .source_unreadable => leaveNote(ctx, .why, why.text()),
            .destination_exists, .too_large, .source_changed, .guest_disk_full, .nothing_to_import, .failed, .unknown, .stopping => {},
        },
    }
    return result;
}

/// Leaves what the walk has to say, when it has something.
fn leaveNote(ctx: *const Context, kind: io.import_notes.Kind, text: []const u8) void {
    if (text.len > 0) journal.writeNote(ctx.journal_dir, ctx.key.op, kind, text) catch |err| switch (err) {
        // The import ends as it does all the same: only the words for it are missing.
        error.WriteFailed, error.ReadFailed, error.NameTooLong, error.OutOfMemory => {},
    };
}

fn runSaying(gpa: std.mem.Allocator, ctx: *const Context, why: *walk.Why) Result {
    // No read of the walk's thread fetches a file that is not on this Mac.
    const policy = walk.NoMaterialize.set();
    defer policy.restore();
    const spec = ctx.spec;
    const effect = ctx.key.effect;
    const d = journal.digest(ctx.key, spec);
    // Until the journal said whether this import's stage is whole, the import may be one issued
    // again whose earlier issue asked the commit: what ends it here is unknown.
    journal.ensureDir(ctx.journal_dir) catch return failed(.unknown, null);

    // 1. A stage this import made whole goes straight to the commit.
    const staged = journal.readStaged(gpa, ctx.journal_dir, effect, d) catch return failed(.unknown, null);
    journal.removeOthers(gpa, ctx.journal_dir, effect, ctx.key.op, staged != null) catch return failed(.unknown, null);
    if (staged) |s| return commit(gpa, ctx, s.nonce, s.summary);
    // The journal read and holds no whole stage of this import: no commit of it was ever asked,
    // since the journal says so, flushed, before one is. What fails from here placed nothing.

    // 2. The plan.
    var opts: walk.Options = .{
        .include_ignored = spec.include_ignored,
        .include_env = spec.include_env,
        .https_remotes = spec.https_remotes,
        .limits = ctx.limits,
        .stopping = ctx.stopping,
        .hooks = ctx.hooks,
        .why = why,
    };
    switch (ctx.excludes_home) {
        .process => {
            opts.home = sys.getenv("HOME");
            opts.xdg_config_home = sys.getenv("XDG_CONFIG_HOME");
        },
        .path => |p| opts.home = p,
        .none => {},
    }
    var root = walk.Root.open(gpa, spec.source, &opts) catch |err| return failed(walkFailure(err), null);
    defer root.close();
    const planned = walk.plan(gpa, &root, &opts) catch |err| return failed(walkFailure(err), null);
    // What the walk goes on without, and that Git ignores what it sends, is said beside what the
    // import comes to.
    leaveNote(ctx, .why, why.text());
    if (planned.ignored) leaveNote(ctx, .ignored, io.import_notes.folder_ignored ++ "\n");

    // 3. The stage, under a fresh nonce journaled before the first byte.
    const before = journal.readSending(gpa, ctx.journal_dir, effect, d) catch return failed(.failed, null);
    const attempts: u8 = if (before) |b| b.attempts +| 1 else 1;
    var nonce_bytes: [8]u8 = undefined;
    sys.randomBytes(&nonce_bytes) catch return failed(.failed, null);
    const nonce = std.mem.readInt(u64, &nonce_bytes, .little) | 1;
    journal.writeSending(ctx.journal_dir, effect, d, .{ .nonce = nonce, .attempts = attempts }) catch return failed(.failed, null);

    var effect_hex: [16]u8 = undefined;
    var nonce_hex: [16]u8 = undefined;
    var bytes_text: [24]u8 = undefined;
    const args = [_][]const u8{
        hex(&effect_hex, effect),
        hex(&nonce_hex, nonce),
        spec.dest,
        std.fmt.bufPrint(&bytes_text, "{d}", .{planned.bytes}) catch return failed(.failed, null),
    };
    const proc = ctx.guest.start(gpa, .stage, &args) catch return failed(.failed, null);
    var session = guest.Session.begin(proc, ctx.stopping, ctx.stage_deadlines.of(planned.bytes, planned.entries));
    const summary = switch (stream(gpa, &root, &opts, &session, attempts)) {
        .staged => |s| s,
        .ended => |r| return r,
    };

    // 4. The journal, flushed before the commit is asked.
    journal.writeStaged(ctx.journal_dir, effect, d, .{ .nonce = nonce, .summary = summary }) catch return failed(.failed, summary);

    // 5. The commit.
    return commit(gpa, ctx, nonce, summary);
}

const Streamed = union(enum) {
    /// The computer said the stage is whole: what was sent into it.
    staged: Summary,
    ended: Result,
};

/// Streams the archive into the stage script of `session` and reads its answer.
fn stream(gpa: std.mem.Allocator, root: *const walk.Root, opts: *const walk.Options, session: *guest.Session, attempts: u8) Streamed {
    var buf: [64 * 1024]u8 = undefined;
    var writer = guest.Session.StreamWriter.init(session, &buf);
    var progress: walk.Progress = .{};
    var summary = walk.streamTracked(gpa, root, opts, &writer.interface, &progress) catch |err| switch (err) {
        error.WriteFailed => {
            switch (session.failure orelse .timed_out) {
                .stopping, .timed_out => |why| {
                    session.abort();
                    return .{ .ended = failed(switch (why) {
                        .stopping => .stopping,
                        .timed_out, .closed => .failed,
                    }, null) };
                },
                // The script stopped reading: it refused, or its tar took the end of the
                // archive and ended before the last write. Only that end makes it say `staged`.
                .closed => {
                    const ended = session.finish() catch |e| return .{ .ended = failed(stageLost(e), null) };
                    if (!progress.ended or !answered(ended, "staged")) return .{ .ended = failed(stageFailure(ended), null) };
                    var sent = progress.summary;
                    sent.attempts = attempts;
                    return .{ .staged = sent };
                },
            }
        },
        error.SourceUnreadable, error.TooLarge, error.SourceChanged, error.NothingToImport, error.Stopping, error.OutOfMemory => {
            session.abort();
            return .{ .ended = failed(walkFailure(err), null) };
        },
    };
    summary.attempts = attempts;
    const ended = session.finish() catch |err| return .{ .ended = failed(stageLost(err), summary) };
    if (!answered(ended, "staged")) return .{ .ended = failed(stageFailure(ended), summary) };
    return .{ .staged = summary };
}

fn hex(buf: *[16]u8, v: u64) []const u8 {
    const digits = "0123456789abcdef";
    var x = v;
    var i: usize = 16;
    while (i > 0) {
        i -= 1;
        buf[i] = digits[@intCast(x & 0xf)];
        x >>= 4;
    }
    return buf;
}

/// Whether the script ended well and said `word`, and only that.
fn answered(ended: guest.Ended, word: []const u8) bool {
    switch (ended.exit) {
        .code => |code| if (code != 0) return false,
        .signal => return false,
    }
    const a = std.mem.trimEnd(u8, ended.answer, "\n");
    return std.mem.eql(u8, a, word) and ended.answer.len <= word.len + 1;
}

/// What a stage whose session gave no end comes to: nothing was placed.
fn stageLost(err: guest.Session.FinishError) Failure {
    return switch (err) {
        error.Stopping => .stopping,
        error.TimedOut, error.WaitFailed => .failed,
    };
}

/// What a stage script's end says, when it did not say `staged`.
fn stageFailure(ended: guest.Ended) Failure {
    return switch (ended.exit) {
        .code => |code| switch (code) {
            guest.exit_destination_exists => .destination_exists,
            guest.exit_disk_full => .guest_disk_full,
            else => .failed,
        },
        .signal => .failed,
    };
}

fn commit(gpa: std.mem.Allocator, ctx: *const Context, nonce: u64, summary: Summary) Result {
    var effect_hex: [16]u8 = undefined;
    var nonce_hex: [16]u8 = undefined;
    const args = [_][]const u8{ hex(&effect_hex, ctx.key.effect), hex(&nonce_hex, nonce), ctx.spec.dest };
    // A commit that did not start may still have run in an earlier try: the rename may be done.
    const proc = ctx.guest.start(gpa, .commit, &args) catch return failed(.unknown, summary);
    var session = guest.Session.begin(proc, ctx.stopping, ctx.commit_deadlines);
    const ended = session.finish() catch |err| return failed(switch (err) {
        error.Stopping => .stopping,
        error.TimedOut, error.WaitFailed => .unknown,
    }, summary);
    if (answered(ended, "done")) return .{ .done = summary };
    return switch (ended.exit) {
        .code => |code| switch (code) {
            guest.exit_destination_exists => failed(.destination_exists, summary),
            // Refused with the item still in the stage: nothing was placed.
            guest.exit_no_stage, guest.exit_not_placed => failed(.failed, summary),
            // 70 after the rename was tried, or before the script held the lock, when the
            // commit of an earlier try may still run: the rename may have run.
            else => failed(.unknown, summary),
        },
        .signal => failed(.unknown, summary),
    };
}

const testing = std.testing;
const fixture = @import("fixture_test.zig");

test {
    _ = tar;
    _ = ignore;
    _ = remotes;
    _ = walk;
    _ = guest;
    _ = journal;
    _ = fixture;
}

/// A Mac side for an import test: a source tree, a journal folder and a home for global excludes.
const Mac = struct {
    tmp: fixture.Tmp,
    stopping: std.atomic.Value(bool) = .init(false),

    fn make() !Mac {
        var tmp = try fixture.Tmp.make();
        errdefer tmp.remove();
        _ = try tmp.mkdir("mac");
        _ = try tmp.mkdir("computer");
        _ = try tmp.mkdir("home");
        return .{ .tmp = tmp };
    }

    fn deinit(m: *Mac) void {
        m.tmp.remove();
    }

    fn file(m: *Mac, rel: []const u8, bytes: []const u8) !void {
        _ = try m.tmp.writeFile(try std.fmt.allocPrint(m.tmp.arena.allocator(), "mac/{s}", .{rel}), bytes);
    }

    fn dir(m: *Mac, rel: []const u8) !void {
        _ = try m.tmp.mkdir(try std.fmt.allocPrint(m.tmp.arena.allocator(), "mac/{s}", .{rel}));
    }

    fn context(m: *Mac, source: []const u8, dest: []const u8, g: Guest) !Context {
        return .{
            .spec = .{ .source = try m.tmp.path(try std.fmt.allocPrint(m.tmp.arena.allocator(), "mac/{s}", .{source})), .dest = dest, .include_ignored = false, .include_env = false, .https_remotes = false },
            .key = .{ .effect = 0x5e, .op = 9, .history = 0xabcdef },
            .journal_dir = try m.tmp.path("computer/imports"),
            .guest = g,
            .stopping = &m.stopping,
            .excludes_home = .{ .path = try m.tmp.path("home") },
        };
    }
};

fn expectDone(r: Result) !Summary {
    return switch (r) {
        .done => |s| s,
        .failed => |f| {
            std.debug.print("import failed: {s}\n", .{@tagName(f.why)});
            return error.TestUnexpectedResult;
        },
    };
}

fn expectFailed(r: Result, why: Failure) !?Summary {
    switch (r) {
        .done => return error.TestUnexpectedResult,
        .failed => |f| {
            if (f.why != why) {
                std.debug.print("import failed: {s}, not {s}\n", .{ @tagName(f.why), @tagName(why) });
                return error.TestUnexpectedResult;
            }
            return f.summary;
        },
    }
}

fn folderLandsWhole(b: *fixture.GuestBox) !void {
    var m = try Mac.make();
    defer m.deinit();
    try m.dir("app");
    try m.dir("app/.git");
    try m.file("app/.git/HEAD", "ref: refs/heads/main\n");
    try m.file("app/.git/config", "[remote \"origin\"]\n\turl = git@github.com:o/app.git\n");
    try m.file("app/.gitignore", "node_modules/\n*.log\n");
    try m.file("app/README.md", "# app\n");
    try m.dir("app/src");
    try m.file("app/src/main.c", "int main(void) { return 0; }\n");
    try m.file("app/.env", "API_KEY=sk-live-1\n");
    try m.file("app/.env.local", "API_KEY=sk-live-2\n");
    try m.dir("app/node_modules");
    try m.dir("app/node_modules/x");
    try m.file("app/node_modules/x/index.js", "module.exports = 1;\n");
    try m.file("app/debug.log", "noise\n");
    const ctx = try m.context("app", "work/app", b.guest);
    const summary = try expectDone(run(testing.allocator, &ctx));
    try testing.expectEqual(@as(u32, 5), summary.files);
    try testing.expectEqual(@as(u32, 3), summary.dirs);
    try testing.expectEqual(@as(u32, 2), summary.skipped_env);
    try testing.expectEqual(@as(u32, 2), summary.skipped_ignored);
    try testing.expectEqual(@as(u16, 1), summary.ssh_remotes);
    try testing.expectEqual(@as(u8, 1), summary.attempts);
    for ([_][]const u8{ "work/app/README.md", "work/app/src/main.c", "work/app/.git/HEAD", "work/app/.git/config", "work/app/.gitignore" }) |p| try testing.expect(try b.exists(p));
    for ([_][]const u8{ "work/app/.env", "work/app/.env.local", "work/app/node_modules", "work/app/debug.log" }) |p| try testing.expect(!try b.exists(p));
    const main_c = try b.read(testing.allocator, "work/app/src/main.c");
    defer testing.allocator.free(main_c);
    try testing.expectEqualStrings("int main(void) { return 0; }\n", main_c);
    // Nothing of the import is left in the computer's working folder.
    try b.shOk("[ -z \"$(ls .ravine/import | grep -v -e '^lock$' -e '\\.done$')\" ]");
}

fn outsideLinkAndEnv(b: *fixture.GuestBox) !void {
    var m = try Mac.make();
    defer m.deinit();
    try m.dir("outside");
    try m.file("outside/secret", "OUTSIDE-SECRET-41\n");
    try m.dir("proj");
    try m.file("proj/clean.txt", "clean\n");
    try m.file("proj/.env", "TOKEN=ENV-SECRET-42\n");
    try fixture.symlink("../outside/secret", try m.tmp.path("mac/proj/leak"));
    try fixture.symlink(try m.tmp.path("mac/outside/secret"), try m.tmp.path("mac/proj/leak-abs"));
    try fixture.symlink("clean.txt", try m.tmp.path("mac/proj/alias"));
    const ctx = try m.context("proj", "proj", b.guest);
    const summary = try expectDone(run(testing.allocator, &ctx));
    try testing.expectEqual(@as(u32, 2), summary.skipped_links_outside);
    try testing.expectEqual(@as(u32, 1), summary.skipped_env);
    try testing.expectEqual(@as(u32, 1), summary.files);
    try testing.expectEqual(@as(u32, 1), summary.links);
    try testing.expect(try b.exists("proj/clean.txt"));
    try testing.expect(try b.exists("proj/alias"));
    try testing.expect(!try b.exists("proj/leak"));
    try testing.expect(!try b.exists("proj/leak-abs"));
    try testing.expect(!try b.exists("proj/.env"));
    // Not a byte of either secret is anywhere under the computer's home.
    try b.shOk("! grep -r -q -e OUTSIDE-SECRET-41 -e ENV-SECRET-42 .");
}

const StopAfter = struct {
    flag: *std.atomic.Value(bool),
    left: u32,

    fn hook(ctx: ?*anyopaque) void {
        const s: *StopAfter = @ptrCast(@alignCast(ctx.?));
        if (s.left == 0) s.flag.store(true, .release) else s.left -= 1;
    }
};

test "import end-to-end, retry, refusal and journal checks run concurrently" {
    const Cases = struct {
        fn folderLands() !void {
            try fixture.eachGuest(folderLandsWhole);
        }

        fn outsideLink() !void {
            try fixture.eachGuest(outsideLinkAndEnv);
        }

        fn retryWithJournal() !void {
            var box = try fixture.GuestBox.local(.{});
            defer box.deinit();
            var m = try Mac.make();
            defer m.deinit();
            try m.dir("app");
            try m.file("app/f", "one\n");
            // The commit's session is lost after the rename: unknown, the stage journaled.
            var ctx = try m.context("app", "app", .{ .local = .{ .home = box.home, .lost_after = .commit, .path_prefix = box.localPathPrefix() } });
            const lost = (try expectFailed(run(testing.allocator, &ctx), .unknown)).?;
            try testing.expectEqual(@as(u32, 1), lost.files);
            try testing.expect(try box.exists("app/f"));
            // The engine starts again and issues the effect again: no new stage, done, the same summary.
            try m.file("app/g", "added after the stage\n");
            ctx.guest = box.guest;
            const summary = try expectDone(run(testing.allocator, &ctx));
            try testing.expectEqual(lost, summary);
            try testing.expectEqual(@as(u8, 1), summary.attempts);
            try testing.expect(!try box.exists("app/g"));
            const d = journal.digest(ctx.key, ctx.spec);
            try testing.expectEqual(@as(u8, 1), (try journal.readSending(testing.allocator, ctx.journal_dir, ctx.key.effect, d)).?.attempts);
        }

        fn commitAfterHangUp() !void {
            var box = try fixture.GuestBox.local(.{});
            defer box.deinit();
            var m = try Mac.make();
            defer m.deinit();
            try m.dir("app");
            try m.file("app/f", "one\n");
            // The session is lost before the commit runs: unknown, with the stage whole and journaled.
            var ctx = try m.context("app", "app", .{ .local = .{ .home = box.home, .lost_before = .commit, .path_prefix = box.localPathPrefix() } });
            _ = try expectFailed(run(testing.allocator, &ctx), .unknown);
            // What a hang-up between the rename and the mark leaves.
            try box.shOk("cd .ravine/import && for s in *.stage; do n=${s%.stage}; : > \"$n.committing\"; mv \"$s/item\" \"$HOME/app\"; done");
            ctx.guest = box.guest;
            _ = try expectDone(run(testing.allocator, &ctx));
            try testing.expect(try box.exists("app/f"));
        }

        fn retryWithoutJournal() !void {
            var box = try fixture.GuestBox.local(.{});
            defer box.deinit();
            var m = try Mac.make();
            defer m.deinit();
            try m.dir("app");
            try m.file("app/f", "one\n");
            // The stage's session is lost after the script ran: failed, nothing journaled as staged.
            var ctx = try m.context("app", "app", .{ .local = .{ .home = box.home, .lost_after = .stage, .path_prefix = box.localPathPrefix() } });
            _ = try expectFailed(run(testing.allocator, &ctx), .failed);
            try testing.expect(!try box.exists("app"));
            const d = journal.digest(ctx.key, ctx.spec);
            try testing.expect(try journal.readStaged(testing.allocator, ctx.journal_dir, ctx.key.effect, d) == null);
            const first = (try journal.readSending(testing.allocator, ctx.journal_dir, ctx.key.effect, d)).?;
            ctx.guest = box.guest;
            const summary = try expectDone(run(testing.allocator, &ctx));
            try testing.expectEqual(@as(u8, 2), summary.attempts);
            const second = (try journal.readSending(testing.allocator, ctx.journal_dir, ctx.key.effect, d)).?;
            try testing.expect(second.nonce != first.nonce);
            try testing.expect(try box.exists("app/f"));
        }

        fn stoppingMidStream() !void {
            var box = try fixture.GuestBox.local(.{});
            defer box.deinit();
            var m = try Mac.make();
            defer m.deinit();
            try m.dir("app");
            for (0..20) |i| try m.file(try std.fmt.allocPrint(m.tmp.arena.allocator(), "app/f{d}", .{i}), fixture.rep("data ", 20_000));
            var ctx = try m.context("app", "app", box.guest);
            var stop: StopAfter = .{ .flag = &m.stopping, .left = 5 };
            ctx.hooks = .{ .ctx = &stop, .between = StopAfter.hook };
            _ = try expectFailed(run(testing.allocator, &ctx), .stopping);
            try testing.expect(!try box.exists("app"));
        }

        fn lostStageAndCommit() !void {
            var box = try fixture.GuestBox.local(.{});
            defer box.deinit();
            var m = try Mac.make();
            defer m.deinit();
            try m.dir("app");
            try m.file("app/f", "one\n");
            var ctx = try m.context("app", "lost", .{ .local = .{ .home = box.home, .lost_before = .stage, .path_prefix = box.localPathPrefix() } });
            _ = try expectFailed(run(testing.allocator, &ctx), .failed);
            ctx = try m.context("app", "lost2", .{ .local = .{ .home = box.home, .lost_after = .commit, .path_prefix = box.localPathPrefix() } });
            ctx.key.effect = 0x60;
            const s = (try expectFailed(run(testing.allocator, &ctx), .unknown)).?;
            try testing.expectEqual(@as(u32, 1), s.files);
        }

        fn guestAndMacRefusals() !void {
            var box = try fixture.GuestBox.local(.{});
            defer box.deinit();
            var m = try Mac.make();
            defer m.deinit();
            try m.dir("app");
            try m.file("app/f", "one\n");
            // A destination that is there: destination_exists, with what was walked unknown (the stage
            // refused before it read).
            try box.shOk("mkdir taken");
            var ctx = try m.context("app", "taken", box.guest);
            ctx.key.effect = 0x61;
            _ = try expectFailed(run(testing.allocator, &ctx), .destination_exists);
            // The Mac's own refusals.
            try m.file(".env", "X=1");
            ctx = try m.context(".env", "env", box.guest);
            ctx.key.effect = 0x62;
            _ = try expectFailed(run(testing.allocator, &ctx), .nothing_to_import);
            ctx = try m.context("missing", "missing", box.guest);
            ctx.key.effect = 0x63;
            _ = try expectFailed(run(testing.allocator, &ctx), .source_unreadable);
            // One stopped over a file of the source says which, by its operation, until the next.
            try m.dir("bad");
            try m.file("bad/.gitignore", fixture.rep("a*", 65));
            ctx = try m.context("bad", "bad", box.guest);
            ctx.key.effect = 0x67;
            ctx.key.op = 0x2a;
            _ = try expectFailed(run(testing.allocator, &ctx), .source_unreadable);
            const why = try m.tmp.readFile(testing.allocator, "computer/imports", "000000000000002a.why");
            defer testing.allocator.free(why);
            try testing.expect(std.mem.indexOf(u8, why, "/mac/bad/.gitignore says what Git ignores here, and it holds a rule with too many stars") != null);
            ctx = try m.context("app", "big", box.guest);
            ctx.key.effect = 0x64;
            ctx.limits.bytes = 2;
            _ = try expectFailed(run(testing.allocator, &ctx), .too_large);
            // The import after it leaves that there: who waited for the first may read it only now.
            try testing.expect(fixture.lexists(try m.tmp.path("computer/imports/000000000000002a.why")));
            // One that went on without a folder above it says which, in the same place.
            try m.dir("shut");
            try m.dir("shut/inner");
            try m.file("shut/inner/f", "one\n");
            const Shut = struct {
                fn act(at: ?*anyopaque) void {
                    _ = std.c.chmod(@ptrCast(at.?), 0);
                }
            };
            const shut = try m.tmp.path("mac/shut");
            if (std.c.geteuid() != 0) {
                ctx = try m.context("shut/inner", "inner", box.guest);
                ctx.key.effect = 0x68;
                ctx.key.op = 0x2b;
                ctx.hooks = .{ .ctx = @constCast(shut.ptr), .above = Shut.act };
                _ = try expectDone(run(testing.allocator, &ctx));
                const said = try m.tmp.readFile(testing.allocator, "computer/imports", "000000000000002b.why");
                defer testing.allocator.free(said);
                try testing.expect(std.mem.indexOf(u8, said, "could not open") != null and std.mem.indexOf(u8, said, "/mac/shut,") != null);
                _ = std.c.chmod(shut.ptr, 0o755);
            }
            // A folder that Git ignores is sent when it is what was chosen, and that is said there too.
            try m.dir("top");
            try fixture.expectRun(&.{ "git", "init", "-q", try m.tmp.path("mac/top") });
            try m.file("top/.gitignore", "secrets/\n");
            try m.dir("top/secrets");
            try m.file("top/secrets/f", "one\n");
            ctx = try m.context("top/secrets", "secrets", box.guest);
            ctx.key.effect = 0x69;
            ctx.key.op = 0x2c;
            try testing.expectEqual(@as(u32, 1), (try expectDone(run(testing.allocator, &ctx))).files);
            // In a file of its own: an older command takes every word of the other for a warning.
            try testing.expect(!fixture.lexists(try m.tmp.path("computer/imports/000000000000002c.why")));
            const note = try m.tmp.readFile(testing.allocator, "computer/imports", "000000000000002c.ignored");
            defer testing.allocator.free(note);
            try testing.expectEqualStrings("Git ignores this folder. It was copied because you chose it.\n", note);
            // A single file lands as the destination itself.
            ctx = try m.context("app/f", "one.txt", box.guest);
            ctx.key.effect = 0x65;
            _ = try expectDone(run(testing.allocator, &ctx));
            const got = try box.read(testing.allocator, "one.txt");
            defer testing.allocator.free(got);
            try testing.expectEqualStrings("one\n", got);
        }

        fn chatterStageDeadline() !void {
            var box = try fixture.GuestBox.local(.{});
            defer box.deinit();
            var m = try Mac.make();
            defer m.deinit();
            try m.dir("app");
            try m.file("app/f", "one\n");
            var ctx = try m.context("app", "app", .{ .local = .{ .home = box.home, .chatter = .stage, .path_prefix = box.localPathPrefix() } });
            ctx.stage_deadlines.first_ms = 80;
            ctx.stage_deadlines.stall_ms = 80;
            // Past this bound the test would end the import itself, as `stopping`.
            var dog: guest.Watchdog = .{ .flag = &m.stopping, .ms = 10_000 };
            try dog.start();
            defer dog.stop();
            _ = try expectFailed(run(testing.allocator, &ctx), .failed);
            try testing.expect(!try box.exists("app"));
        }

        fn commitRefusedBeforeRename() !void {
            var box = try fixture.GuestBox.local(.{});
            defer box.deinit();
            var m = try Mac.make();
            defer m.deinit();
            try m.dir("app");
            try m.file("app/f", "one\n");
            // A file where the destination's folder would be made.
            try box.shOk("printf theirs > blocked");
            const ctx = try m.context("app", "blocked/app", box.guest);
            const s = (try expectFailed(run(testing.allocator, &ctx), .failed)).?;
            try testing.expectEqual(@as(u32, 1), s.files);
            try box.shOk("[ \"$(cat blocked)\" = theirs ]");
        }

        fn journalUnreadable() !void {
            var box = try fixture.GuestBox.local(.{});
            defer box.deinit();
            var m = try Mac.make();
            defer m.deinit();
            try m.dir("app");
            try m.file("app/f", "one\n");
            // The computer's folder is gone: the journal's folder cannot be made.
            var ctx = try m.context("app", "app", box.guest);
            ctx.journal_dir = try m.tmp.path("gone/imports");
            try testing.expectEqual(@as(?Summary, null), try expectFailed(run(testing.allocator, &ctx), .unknown));
            // This import's `staged` file does not read.
            ctx = try m.context("app", "app", box.guest);
            _ = try m.tmp.mkdir("computer/imports");
            _ = try m.tmp.mkdir("computer/imports/000000000000005e.staged");
            _ = try expectFailed(run(testing.allocator, &ctx), .unknown);
            try testing.expect(!try box.exists("app"));
            // The journal's folder cannot be listed, unless the tests run as a user no mode stops.
            ctx.key.effect = 0x70;
            try sys.chmod(ctx.journal_dir, 0);
            const listed = if (sys.listDir(testing.allocator, ctx.journal_dir)) |names| blk: {
                sys.freeNames(testing.allocator, names);
                break :blk true;
            } else |_| false;
            if (!listed) _ = try expectFailed(run(testing.allocator, &ctx), .unknown);
            try sys.chmod(ctx.journal_dir, 0o700);
            // Once the journal read and held no stage of this import, no commit was ever asked: what
            // fails after that placed nothing.
            ctx.key.effect = 0x71;
            try testing.expectEqual(@as(c_int, 0), std.c.rmdir(try m.tmp.path("computer/imports/000000000000005e.staged")));
            _ = try m.tmp.mkdir("computer/imports/0000000000000071.sending");
            _ = try expectFailed(run(testing.allocator, &ctx), .failed);
            try testing.expect(!try box.exists("app"));
        }
    };

    try fixture.runCases(if (fixture.linuxHost() != null) 1 else 8, &.{
        Cases.chatterStageDeadline,
        Cases.guestAndMacRefusals,
        Cases.lostStageAndCommit,
        Cases.retryWithJournal,
        Cases.retryWithoutJournal,
        Cases.commitAfterHangUp,
        Cases.folderLands,
        Cases.outsideLink,
        Cases.stoppingMidStream,
        Cases.commitRefusedBeforeRename,
        Cases.journalUnreadable,
    });
}
