//! What the import's tests share: a temporary directory of their own, and programs of the system
//! (tar, git, sh) run with their output read.

const std = @import("std");
const io = @import("io");
const guest = @import("guest.zig");
const ignore = @import("ignore.zig");

const c = std.c;
const sys = io.sys;
const testing = std.testing;

/// A directory a test makes and removes, with every path it hands out kept until then.
pub const Tmp = struct {
    arena: std.heap.ArenaAllocator,
    root: [:0]const u8,

    pub fn make() !Tmp {
        return makeWith(testing.allocator);
    }

    pub fn makeWith(gpa: std.mem.Allocator) !Tmp {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        errdefer arena.deinit();
        var rnd: [8]u8 = undefined;
        try sys.randomBytes(&rnd);
        const base = sys.getenv("ATELIER_TMP") orelse sys.getenv("TMPDIR") orelse "/tmp";
        const root = try std.fmt.allocPrintSentinel(arena.allocator(), "{s}/imp-{x}", .{ std.mem.trimEnd(u8, base, "/"), std.mem.readInt(u64, &rnd, .little) }, 0);
        try sys.mkdirExclusive(root);
        return .{ .arena = arena, .root = root };
    }

    pub fn remove(t: *Tmp) void {
        const gpa = t.arena.child_allocator;
        if (!removeNode(gpa, t.root)) {
            // Folders a test made unreadable are opened again first, so that all of it goes.
            if (run(gpa, &.{ "/bin/chmod", "-R", "u+rwx", t.root }, "", null)) |r| gpa.free(r.out) else |err| leftBehind(t.root, err);
            if (run(gpa, &.{ "/bin/rm", "-rf", t.root }, "", null)) |r| gpa.free(r.out) else |err| leftBehind(t.root, err);
        }
        t.arena.deinit();
    }

    fn removeNode(gpa: std.mem.Allocator, p: [:0]const u8) bool {
        const info = sys.stat(p) catch |err| switch (err) {
            error.NotFound => return true,
            else => return false,
        };
        switch (info.kind) {
            .directory => {},
            .file, .socket, .symlink, .other => return c.unlink(p.ptr) == 0,
        }
        // Real directory (never a symlink): restore owner rwx before recursing so non-directory
        // children (including symlinks) unlink cleanly without ever following symlinks.
        if ((info.mode & 0o700) != 0o700) {
            sys.chmod(p, 0o700) catch return false;
        }
        const names = sys.listDir(gpa, p) catch return false;
        defer sys.freeNames(gpa, names);
        for (names) |name| {
            var child_buf: sys.PathBuf = undefined;
            const child = sys.pathZ(&child_buf, "{s}/{s}", .{ p, name }) catch return false;
            if (!removeNode(gpa, child)) return false;
        }
        return c.rmdir(p.ptr) == 0;
    }

    /// The path of `rel` under the directory, ended by a zero byte.
    pub fn path(t: *Tmp, rel: []const u8) ![:0]const u8 {
        if (rel.len == 0) return try t.arena.allocator().dupeSentinel(u8, t.root, 0);
        return std.fmt.allocPrintSentinel(t.arena.allocator(), "{s}/{s}", .{ t.root, rel }, 0);
    }

    pub fn join(t: *Tmp, a: []const u8, b: []const u8) ![:0]const u8 {
        return std.fmt.allocPrintSentinel(t.arena.allocator(), "{s}/{s}/{s}", .{ t.root, a, b }, 0);
    }

    pub fn mkdir(t: *Tmp, rel: []const u8) ![:0]const u8 {
        const p = try t.path(rel);
        if (c.mkdir(p.ptr, 0o755) != 0) return error.MkdirFailed;
        return p;
    }

    pub fn writeFile(t: *Tmp, rel: []const u8, bytes: []const u8) ![:0]const u8 {
        const p = try t.path(rel);
        const fd = c.open(p.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true }, @as(c.mode_t, 0o644));
        if (fd < 0) return error.OpenFailed;
        defer sys.close(fd);
        try sys.writeAll(fd, bytes);
        return p;
    }

    pub fn readFile(t: *Tmp, gpa: std.mem.Allocator, dir: []const u8, rel: []const u8) ![]u8 {
        const p = try t.join(dir, rel);
        return sys.readFileAlloc(gpa, p, 1 << 30);
    }

    pub fn readLink(t: *Tmp, buf: []u8, dir: []const u8, rel: []const u8) ![]const u8 {
        const p = try t.join(dir, rel);
        const n = c.readlink(p.ptr, buf.ptr, buf.len);
        if (n < 0) return error.NotALink;
        return buf[0..@intCast(n)];
    }

    pub fn lstat(t: *Tmp, dir: []const u8, rel: []const u8) !sys.Info {
        return sys.stat(try t.join(dir, rel));
    }
};

/// A folder laid out as Git lays out a Git directory: `HEAD`, `objects` and `refs`.
pub fn makeGitDir(tmp: *Tmp, rel: []const u8) !void {
    const a = tmp.arena.allocator();
    _ = try tmp.mkdir(rel);
    _ = try tmp.writeFile(try std.fmt.allocPrint(a, "{s}/HEAD", .{rel}), "ref: refs/heads/main\n");
    _ = try tmp.mkdir(try std.fmt.allocPrint(a, "{s}/objects", .{rel}));
    _ = try tmp.mkdir(try std.fmt.allocPrint(a, "{s}/refs", .{rel}));
}

/// Says that a test's folder could not be removed: it is left behind, and the test goes on.
fn leftBehind(path: []const u8, err: anyerror) void {
    std.debug.print("{s} was not removed: {s}\n", .{ path, @errorName(err) });
}

pub fn lexists(p: []const u8) bool {
    var buf: sys.PathBuf = undefined;
    const z = sys.pathZ(&buf, "{s}", .{p}) catch return false;
    _ = sys.stat(z) catch return false;
    return true;
}

pub fn symlink(text: []const u8, at: []const u8) !void {
    var tb: sys.PathBuf = undefined;
    var ab: sys.PathBuf = undefined;
    if (c.symlink((try sys.pathZ(&tb, "{s}", .{text})).ptr, (try sys.pathZ(&ab, "{s}", .{at})).ptr) != 0) return error.SymlinkFailed;
}

pub fn rename(from: []const u8, to: []const u8) !void {
    var fb: sys.PathBuf = undefined;
    var tb: sys.PathBuf = undefined;
    try sys.rename(try sys.pathZ(&fb, "{s}", .{from}), try sys.pathZ(&tb, "{s}", .{to}));
}

pub const Ran = struct { code: u8, out: []u8 };

/// Runs `argv` (a full path first, or a name found in `/usr/bin` or `/bin`) with `input` on its
/// standard input; its exit code and all it printed. `home` is its `HOME`.
pub fn run(gpa: std.mem.Allocator, argv: []const []const u8, input: []const u8, home: ?[]const u8) !Ran {
    var path_buf: sys.PathBuf = undefined;
    const exe: [:0]const u8 = if (argv[0][0] == '/') try sys.pathZ(&path_buf, "{s}", .{argv[0]}) else blk: {
        for ([_][]const u8{ "/usr/bin", "/bin" }) |dir| {
            const p = try sys.pathZ(&path_buf, "{s}/{s}", .{ dir, argv[0] });
            if (lexists(p)) break :blk p;
        }
        return error.NotFound;
    };
    var home_buf: [1100]u8 = undefined;
    const home_env = try std.fmt.bufPrint(&home_buf, "HOME={s}", .{home orelse "/nonexistent"});
    const env = [_][]const u8{ "PATH=/usr/bin:/bin", "LANG=C", home_env };
    return runEnv(gpa, exe, argv, input, &env);
}

/// `run`, `exe` given whole, with the environment `env`.
pub fn runEnv(gpa: std.mem.Allocator, exe: [:0]const u8, argv: []const []const u8, input: []const u8, env: []const []const u8) !Ran {
    var proc = try guest.Process.start(gpa, exe, argv, env);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    // The input written and all of the output read, together, so neither side waits on the other.
    var done: usize = 0;
    if (input.len == 0) proc.closeInput();
    var buf: [65536]u8 = undefined;
    while (proc.output) |fd| {
        var fds = [2]io.socket.PollFd{
            .{ .fd = fd, .events = io.socket.poll_in, .revents = 0 },
            .{ .fd = proc.input orelse -1, .events = io.socket.poll_out, .revents = 0 },
        };
        _ = try io.socket.pollMany(fds[0..if (proc.input == null) 1 else 2], 1000);
        if (proc.input) |in_fd| if (fds[1].revents != 0) {
            const n = c.send(in_fd, input[done..].ptr, input.len - done, guest.send_flags);
            if (n > 0) done += @intCast(n);
            if (n < 0) switch (c.errno(n)) {
                .AGAIN => {},
                // The reader is gone: nothing more of the input is taken.
                else => done = input.len,
            };
            if (done == input.len) proc.closeInput();
        };
        if (fds[0].revents == 0) continue;
        const n = c.read(fd, &buf, buf.len);
        if (n < 0) switch (c.errno(n)) {
            .AGAIN, .INTR => continue,
            else => return error.ReadFailed,
        };
        if (n == 0) break;
        try out.appendSlice(gpa, buf[0..@intCast(n)]);
    }
    const exit = try proc.wait();
    return .{ .code = switch (exit) {
        .code => |code| code,
        .signal => 128,
    }, .out = try out.toOwnedSlice(gpa) };
}

/// Runs `argv` and fails unless it exits 0.
pub fn expectRun(argv: []const []const u8) !void {
    return expectRunWith(testing.allocator, argv);
}

/// Runs `argv` using `gpa` and fails unless it exits 0.
pub fn expectRunWith(gpa: std.mem.Allocator, argv: []const []const u8) !void {
    const r = try run(gpa, argv, "", null);
    defer gpa.free(r.out);
    if (r.code != 0) {
        std.debug.print("{s} exited {d}: {s}\n", .{ argv[0], r.code, r.out });
        return error.TestUnexpectedResult;
    }
}

extern "c" fn clonefile(src: [*:0]const u8, dst: [*:0]const u8, flags: u32) c_int;

/// Whether the Git of this machine is `major.minor` or later: a server's is often years older than a
/// Mac's, and what a test holds against the real Git is what that one does.
pub fn gitSince(major: u32, minor: u32) !bool {
    const ran = try run(std.testing.allocator, &.{ "git", "--version" }, "", null);
    defer std.testing.allocator.free(ran.out);
    var numbers = std.mem.tokenizeAny(u8, ran.out, "git version.");
    const got_major = try std.fmt.parseInt(u32, numbers.next() orelse return error.TestUnexpectedResult, 10);
    const got_minor = try std.fmt.parseInt(u32, numbers.next() orelse return error.TestUnexpectedResult, 10);
    return got_major > major or (got_major == major and got_minor >= minor);
}

/// A once-initialized empty `.git` directory cloned into test repositories instead of spawning
/// `git init -q` for every case.
pub const GitTemplate = struct {
    tmp: Tmp,
    git_dir: [:0]const u8,
    /// Which way the Git of this machine reads patterns.
    reads: ignore.Git,

    pub fn init(gpa: std.mem.Allocator) !GitTemplate {
        var tmp = try Tmp.makeWith(gpa);
        errdefer tmp.remove();
        const repo = try tmp.mkdir("tpl");
        try expectRunWith(gpa, &.{ "git", "init", "-q", repo });
        const git_dir = try tmp.path("tpl/.git");
        return .{ .tmp = tmp, .git_dir = git_dir, .reads = if (try gitSince(2, 52)) .since_2_52 else .before_2_52 };
    }

    /// Whether Git ignores `path`, which is not there, in a repository with `patterns` alone. For
    /// one thread at a time.
    pub fn ignores(self: *GitTemplate, patterns: []const u8, path: []const u8) !bool {
        _ = try self.tmp.writeFile("tpl/.git/info/exclude", patterns);
        const ran = try run(self.tmp.arena.allocator(), &.{ "git", "-C", try self.tmp.path("tpl"), "-c", "core.excludesFile=/dev/null", "check-ignore", "-q", "--no-index", path }, "", null);
        _ = try self.tmp.writeFile("tpl/.git/info/exclude", "");
        return switch (ran.code) {
            0 => true,
            1 => false,
            else => error.TestUnexpectedResult,
        };
    }

    pub fn deinit(self: *GitTemplate) void {
        self.tmp.remove();
    }

    /// Clones the template `.git` tree into `{dst_repo}/.git`.
    pub fn cloneInto(self: *const GitTemplate, gpa: std.mem.Allocator, dst_repo: []const u8) !void {
        var dst_buf: sys.PathBuf = undefined;
        const dst_git = try sys.pathZ(&dst_buf, "{s}/.git", .{dst_repo});
        if (sys.is_darwin) {
            if (clonefile(self.git_dir.ptr, dst_git.ptr, 0) == 0) return;
        }
        try copyTree(gpa, self.git_dir, dst_git);
    }

    fn copyTree(gpa: std.mem.Allocator, src: [:0]const u8, dst: [:0]const u8) !void {
        const info = try sys.stat(src);
        switch (info.kind) {
            .directory => {
                if (c.mkdir(dst.ptr, 0o755) != 0) return error.MkdirFailed;
                const names = try sys.listDir(gpa, src);
                defer sys.freeNames(gpa, names);
                for (names) |name| {
                    var sb: sys.PathBuf = undefined;
                    var db: sys.PathBuf = undefined;
                    try copyTree(
                        gpa,
                        try sys.pathZ(&sb, "{s}/{s}", .{ src, name }),
                        try sys.pathZ(&db, "{s}/{s}", .{ dst, name }),
                    );
                }
            },
            .file => {
                const bytes = try sys.readFileAlloc(gpa, src, 4 << 20);
                defer gpa.free(bytes);
                const fd = while (true) {
                    const rc = c.open(dst.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true }, @as(c.mode_t, @intCast(info.mode & 0o777)));
                    if (rc >= 0) break rc;
                    switch (c.errno(rc)) {
                        .INTR => continue,
                        else => return error.OpenFailed,
                    }
                };
                defer sys.close(fd);
                try sys.writeAll(fd, bytes);
            },
            .symlink => {
                var target: [4096]u8 = undefined;
                const n = c.readlink(src.ptr, &target, target.len);
                if (n < 0 or @as(usize, @intCast(n)) >= target.len) return error.NotALink;
                try symlink(target[0..@intCast(n)], dst);
            },
            .socket, .other => {},
        }
    }
};

/// Runs `case` for each of `0..n`, side by side on up to `most` threads, each with memory of its
/// own that a leak fails. The first case that fails is named, no other is begun after it, and its
/// error is the test's.
pub fn eachCase(most: usize, n: usize, ctx: anytype, comptime case: fn (@TypeOf(ctx), std.mem.Allocator, usize) anyerror!void) !void {
    const Pool = struct {
        ctx: @TypeOf(ctx),
        n: usize,
        next: std.atomic.Value(usize) = .init(0),
        failed: std.atomic.Value(bool) = .init(false),
        mutex: sys.Mutex = .{},
        err: ?anyerror = null,

        fn work(p: *@This()) void {
            var memory: std.heap.DebugAllocator(.{}) = .init;
            while (!p.failed.load(.acquire)) {
                const i = p.next.fetchAdd(1, .monotonic);
                if (i >= p.n) break;
                case(p.ctx, memory.allocator(), i) catch |err| {
                    std.debug.print("case {d} failed: {s}\n", .{ i, @errorName(err) });
                    p.fail(err);
                };
            }
            switch (memory.deinit()) {
                .ok => {},
                .leak => p.fail(error.MemoryLeak),
            }
        }

        fn fail(p: *@This(), err: anyerror) void {
            p.mutex.lock();
            defer p.mutex.unlock();
            if (p.err == null) p.err = err;
            p.failed.store(true, .release);
        }
    };
    const workers_max = 16;
    std.debug.assert(most <= workers_max);
    const cpus = std.Thread.getCpuCount() catch 4;
    var pool: Pool = .{ .ctx = ctx, .n = n };
    var threads: [workers_max]std.Thread = undefined;
    var spawned: usize = 0;
    {
        defer for (threads[0..spawned]) |t| t.join();
        errdefer pool.failed.store(true, .release);
        while (spawned < @min(most, n, @max(cpus, 2))) : (spawned += 1) {
            threads[spawned] = try std.Thread.spawn(.{}, Pool.work, .{&pool});
        }
    }
    if (pool.err) |err| return err;
}

/// Runs each of `cases`, side by side on up to `most` threads (`eachCase`).
pub fn runCases(most: usize, cases: []const *const fn () anyerror!void) !void {
    return eachCase(most, cases.len, cases, struct {
        fn run(all: []const *const fn () anyerror!void, _: std.mem.Allocator, i: usize) anyerror!void {
            return all[i]();
        }
    }.run);
}

/// `s` written `n` times, known at compile time.
pub fn rep(comptime s: []const u8, comptime n: usize) *const [s.len * n]u8 {
    const out = comptime blk: {
        @setEvalBranchQuota(100_000);
        var o: [s.len * n]u8 = undefined;
        for (0..n) |i| @memcpy(o[i * s.len ..][0..s.len], s);
        break :blk o;
    };
    return &out;
}

/// Whether the volume of `p` tells names apart only by case.
pub fn caseInsensitive(p: []const u8) !bool {
    var buf: sys.PathBuf = undefined;
    const fd = try sys.openDir(try sys.pathZ(&buf, "{s}", .{p}));
    defer sys.close(fd);
    return @import("walk.zig").caseInsensitive(fd);
}

/// The Linux machine the guest tests also run against, when `RAVINE_IMPORT_LINUX_HOST` names one.
pub fn linuxHost() ?[]const u8 {
    const h = sys.getenv("RAVINE_IMPORT_LINUX_HOST") orelse return null;
    return if (h.len == 0) null else h;
}

/// A guest home the scripts run in: on this machine, or on the Linux machine.
pub const GuestBox = struct {
    arena: std.heap.ArenaAllocator,
    tmp: ?Tmp,
    home: []const u8,
    guest: guest.Guest,

    pub const LocalOptions = struct { portable: bool = sys.is_darwin };

    pub fn local(opts: LocalOptions) !GuestBox {
        var tmp = try Tmp.make();
        errdefer tmp.remove();
        const home = try tmp.mkdir("home");
        // Avoid host-wide `sync(2)` stalls in local test runs; `guest.zig` verifies real `flush`
        // ordering explicitly via `Bin` and its recording `sync` stub.
        const bin = try tmp.mkdir("bin");
        var sync_buf: sys.PathBuf = undefined;
        _ = try io.remote.writeTestExecutable(bin, "sync", "#!/bin/sh\nexit 0\n", 0o755, &sync_buf);
        return .{ .arena = .init(testing.allocator), .tmp = tmp, .home = home, .guest = .{ .local = .{ .home = home, .portable = opts.portable, .path_prefix = bin } } };
    }

    pub fn localPathPrefix(b: *const GuestBox) ?[]const u8 {
        return switch (b.guest) {
            .local => |l| l.path_prefix,
            .ssh, .remote => null,
        };
    }

    pub fn remote(host: []const u8) !GuestBox {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        errdefer arena.deinit();
        const a = arena.allocator();
        var g: guest.RemoteGuest = .{ .host = try a.dupe(u8, host), .home = "", .local_home = sys.getenv("HOME"), .auth_sock = sys.getenv("SSH_AUTH_SOCK") };
        const made = try runEnv(testing.allocator, "/usr/bin/ssh", try g.argv(a, "mktemp -d /tmp/ravine-import-XXXXXX"), "", try g.env(a));
        defer testing.allocator.free(made.out);
        if (made.code != 0) {
            std.debug.print("mktemp on {s} exited {d}: {s}\n", .{ host, made.code, made.out });
            return error.NoLinuxHost;
        }
        g.home = try a.dupe(u8, std.mem.trimEnd(u8, made.out, "\n"));
        return .{ .arena = arena, .tmp = null, .home = g.home, .guest = .{ .remote = g } };
    }

    pub fn deinit(b: *GuestBox) void {
        if (b.tmp) |*t| t.remove() else {
            if (b.sh("cd / && rm -rf \"$HOME\"")) |r| testing.allocator.free(r.out) else |err| leftBehind(b.home, err);
        }
        b.arena.deinit();
    }

    pub const Answer = struct {
        code: u8,
        buf: [guest.answer_max]u8 = undefined,
        len: usize = 0,

        pub fn answer(a: *const Answer) []const u8 {
            return a.buf[0..a.len];
        }
    };

    /// Runs the script of `which` with `args`, `archive` on its input.
    pub fn step(b: *GuestBox, which: guest.Step, args: []const []const u8, archive: []const u8) !Answer {
        var stop: std.atomic.Value(bool) = .init(false);
        var s = guest.Session.begin(try b.guest.start(testing.allocator, which, args), &stop, .{});
        s.writeAll(archive) catch |err| switch (err) {
            // A script that ended before it read its input.
            error.WriteFailed => try testing.expectEqual(guest.Session.Failure.closed, s.failure.?),
        };
        const ended = try s.finish();
        var out: Answer = .{ .code = switch (ended.exit) {
            .code => |code| code,
            .signal => 128,
        } };
        @memcpy(out.buf[0..ended.answer.len], ended.answer);
        out.len = ended.answer.len;
        return out;
    }

    /// Runs `cmd` in the guest's shell, in its home.
    pub fn sh(b: *GuestBox, cmd: []const u8) !Ran {
        const a = b.arena.allocator();
        const line = try std.fmt.allocPrint(a, "cd \"$HOME\" && {s}", .{cmd});
        switch (b.guest) {
            .local => return run(testing.allocator, &.{ "/bin/sh", "-c", line }, "", b.home),
            .remote => |*g| {
                var full: std.Io.Writer.Allocating = .init(a);
                try full.writer.writeAll("HOME=");
                try guest.quote(&full.writer, b.home);
                try full.writer.writeAll(" sh -c ");
                try guest.quote(&full.writer, line);
                return runEnv(testing.allocator, "/usr/bin/ssh", try g.argv(a, full.written()), "", try g.env(a));
            },
            .ssh => return error.TestUnexpectedResult,
        }
    }

    pub fn shOk(b: *GuestBox, cmd: []const u8) !void {
        const r = try b.sh(cmd);
        defer testing.allocator.free(r.out);
        if (r.code != 0) {
            std.debug.print("{s} exited {d}: {s}\n", .{ cmd, r.code, r.out });
            return error.TestUnexpectedResult;
        }
    }

    /// Whether `rel`, under the guest's home, is there, of any kind.
    pub fn exists(b: *GuestBox, rel: []const u8) !bool {
        switch (b.guest) {
            .local => {
                var pb: sys.PathBuf = undefined;
                const full = try sys.pathZ(&pb, "{s}/{s}", .{ b.home, rel });
                return lexists(full);
            },
            .remote, .ssh => {},
        }
        var w: std.Io.Writer.Allocating = .init(b.arena.allocator());
        try w.writer.writeAll("[ -e ");
        try guest.quote(&w.writer, rel);
        try w.writer.writeAll(" ] || [ -L ");
        try guest.quote(&w.writer, rel);
        try w.writer.writeAll(" ]");
        const r = try b.sh(w.written());
        defer testing.allocator.free(r.out);
        return r.code == 0;
    }

    /// What the file `rel` under the guest's home holds.
    pub fn read(b: *GuestBox, gpa: std.mem.Allocator, rel: []const u8) ![]u8 {
        switch (b.guest) {
            .local => {
                var pb: sys.PathBuf = undefined;
                const full = try sys.pathZ(&pb, "{s}/{s}", .{ b.home, rel });
                return sys.readFileAlloc(gpa, full, 1 << 30);
            },
            .remote, .ssh => {},
        }
        var w: std.Io.Writer.Allocating = .init(b.arena.allocator());
        try w.writer.writeAll("cat ");
        try guest.quote(&w.writer, rel);
        const r = try b.sh(w.written());
        if (r.code != 0) {
            gpa.free(r.out);
            return error.TestUnexpectedResult;
        }
        return r.out;
    }
};

/// Runs `f` against a guest on this machine, then against the Linux machine when there is one.
pub fn eachGuest(f: *const fn (*GuestBox) anyerror!void) !void {
    {
        var b = try GuestBox.local(.{});
        defer b.deinit();
        try f(&b);
    }
    const host = linuxHost() orelse {
        std.debug.print("skipped: no Linux host\n", .{});
        return;
    };
    var b = try GuestBox.remote(host);
    defer b.deinit();
    try f(&b);
}

test "every case runs once, and one that fails fails the test with its own error" {
    var ran: [40]std.atomic.Value(u32) = @splat(.init(0));
    const Counts = *[ran.len]std.atomic.Value(u32);
    try eachCase(8, ran.len, @as(Counts, &ran), struct {
        fn run(counts: Counts, _: std.mem.Allocator, i: usize) anyerror!void {
            _ = counts[i].fetchAdd(1, .monotonic);
        }
    }.run);
    for (&ran) |*count| try testing.expectEqual(@as(u32, 1), count.load(.monotonic));
    try testing.expectError(error.Planted, eachCase(8, ran.len, {}, struct {
        fn run(_: void, _: std.mem.Allocator, i: usize) anyerror!void {
            if (i == 7) return error.Planted;
        }
    }.run));
}
