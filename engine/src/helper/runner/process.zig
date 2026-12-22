//! What `ravine-helper` needs of its own process, whichever way it runs: where its program is, which
//! libkrun it opens (`libkrun.dylib` on a Mac, `libkrun.so` on Linux), a pipe that SIGTERM and
//! SIGINT write to, and a pseudo-terminal for the guest's console.

const std = @import("std");
const builtin = @import("builtin");
const io = @import("io");

const c = std.c;
const sys = io.sys;

pub const Fd = sys.Fd;

const is_darwin = builtin.os.tag.isDarwin();

extern "c" fn _NSGetExecutablePath(buf: [*]u8, bufsize: *u32) c_int;
extern "c" fn openpty(master: *c_int, slave: *c_int, name: ?[*]u8, termp: ?*const anyopaque, winp: ?*const anyopaque) c_int;

pub const ExePathError = error{ NotFound, NameTooLong };

/// The full path of this program, links resolved, in `buf`.
pub fn selfExePath(buf: *sys.PathBuf) ExePathError![:0]const u8 {
    var raw: sys.PathBuf = @splat(0);
    if (is_darwin) {
        var size: u32 = raw.len;
        if (_NSGetExecutablePath(&raw, &size) != 0) return error.NameTooLong;
    } else {
        const n = c.readlink("/proc/self/exe", &raw, raw.len);
        if (n <= 0) return error.NotFound;
        const len: usize = @intCast(n);
        if (len >= raw.len) return error.NameTooLong;
        raw[len] = 0;
    }
    const given = std.mem.sliceTo(&raw, 0);
    var real: [sys.path_max]u8 = undefined;
    const resolved = sys.realpath(raw[0..given.len :0], &real) catch |err| switch (err) {
        error.NameTooLong => return error.NameTooLong,
        error.NotFound, error.AccessDenied, error.OpenFailed, error.AlreadyExists => return error.NotFound,
    };
    return sys.pathZ(buf, "{s}", .{resolved}) catch |err| switch (err) {
        error.NameTooLong => error.NameTooLong,
    };
}

/// The directory of a path: everything before its last `/`, or `.` when it has none.
pub fn dirOf(path: []const u8) []const u8 {
    const slash = std.mem.lastIndexOfScalar(u8, path, '/') orelse return ".";
    if (slash == 0) return "/";
    return path[0..slash];
}

/// The names libkrun's library has beside the program: on Linux the name a build links against,
/// then the name the loader asks for.
const libkrun_names: []const []const u8 = if (is_darwin) &.{"libkrun.dylib"} else &.{ "libkrun.so", "libkrun.so.1" };

/// Where an install puts libkrun relative to the program's folder, after the folder itself:
/// on Linux, the `lib` beside a `bin`. On a Mac the app bundle's `Frameworks` is `dlopen`'s to
/// find (`libkrun_last`).
const libkrun_beside: []const []const u8 = if (is_darwin) &.{"."} else &.{ ".", "../lib" };

/// Where a Linux system keeps a library installed for every program: what `make install` and
/// the distributions' packages use. A Mac has none: its libkrun is in the app.
const libkrun_system: []const []const u8 = if (is_darwin) &.{} else &.{
    "/usr/local/lib",
    "/usr/local/lib64",
    "/usr/lib",
    "/usr/lib64",
    "/usr/lib/" ++ @tagName(builtin.cpu.arch) ++ "-linux-gnu",
};

/// What `dlopen` is given when no file was found: on a Mac the app bundle's layout, which it
/// reads itself, and on Linux the library's name alone, which the loader looks for where the
/// system is set up to keep libraries.
const libkrun_last = if (is_darwin) "@executable_path/../Frameworks/libkrun.dylib" else "libkrun.so.1";

/// Whether a library is at `path`: a file, or a link to one.
pub fn libraryAt(path: [:0]const u8) bool {
    const info = sys.stat(path) catch |err| switch (err) {
        error.NotFound, error.AccessDenied, error.OpenFailed, error.NameTooLong, error.AlreadyExists => return false,
    };
    return switch (info.kind) {
        .file, .symlink => true,
        .directory, .socket, .other => false,
    };
}

/// Where libkrun is, in the order the helper looks: the path given with `--libkrun`, else
/// `$RAVINE_LIBKRUN` when set and not empty, else the library beside the program when there is
/// one (on Linux also in the `lib` beside the program's `bin`), else on Linux the one installed
/// for the whole system, else what `dlopen` finds by itself (`libkrun_last`).
pub fn libkrunPath(buf: *sys.PathBuf, given: ?[]const u8, env: ?[]const u8, exe: ?[]const u8) error{NameTooLong}![:0]const u8 {
    return libkrunPathWith(buf, given, env, exe, libraryAt);
}

/// `libkrunPath`, asking `there` whether a library is at a path.
fn libkrunPathWith(buf: *sys.PathBuf, given: ?[]const u8, env: ?[]const u8, exe: ?[]const u8, there: *const fn ([:0]const u8) bool) error{NameTooLong}![:0]const u8 {
    if (given) |g| return sys.pathZ(buf, "{s}", .{g});
    if (env) |e| {
        if (e.len > 0) return sys.pathZ(buf, "{s}", .{e});
    }
    if (exe) |p| {
        for (libkrun_beside) |folder| for (libkrun_names) |name| {
            const candidate = if (std.mem.eql(u8, folder, "."))
                try sys.pathZ(buf, "{s}/{s}", .{ dirOf(p), name })
            else
                try sys.pathZ(buf, "{s}/{s}/{s}", .{ dirOf(p), folder, name });
            if (there(candidate)) return candidate;
        };
    }
    for (libkrun_system) |folder| for (libkrun_names) |name| {
        const candidate = try sys.pathZ(buf, "{s}/{s}", .{ folder, name });
        if (there(candidate)) return candidate;
    };
    return sys.pathZ(buf, "{s}", .{libkrun_last});
}

/// A file the helper needs, found the way `libkrunPath` finds libkrun: given, else from the
/// environment when set and not empty, else at `beside` relative to the program's directory.
pub fn assetPath(buf: *sys.PathBuf, given: ?[]const u8, env: ?[]const u8, exe: ?[]const u8, beside: []const u8) error{ NameTooLong, NotFound }![:0]const u8 {
    if (given) |g| return sys.pathZ(buf, "{s}", .{g});
    if (env) |e| {
        if (e.len > 0) return sys.pathZ(buf, "{s}", .{e});
    }
    const p = exe orelse return error.NotFound;
    return sys.pathZ(buf, "{s}/{s}", .{ dirOf(p), beside });
}

/// The write end of the pipe SIGTERM and SIGINT wake: a signal handler may only write.
var stop_fd = std.atomic.Value(c_int).init(-1);

fn onStopSignal(_: std.posix.SIG) callconv(.c) void {
    const fd = stop_fd.load(.acquire);
    if (fd < 0) return;
    const b = [1]u8{1};
    _ = c.write(fd, &b, 1);
}

/// SIGTERM and SIGINT write a byte to `wake`, which a thread of the helper watches and answers
/// with a clean stop; SIGPIPE is ignored, so a write to a peer that left fails rather than ends
/// the helper. `wake` must outlive the process's handling of the two signals.
pub fn catchStopSignals(wake: *const sys.Wake) void {
    stop_fd.store(wake.write_fd, .release);
    var act: std.posix.Sigaction = .{
        .handler = .{ .handler = onStopSignal },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    std.posix.sigaction(.TERM, &act, null);
    std.posix.sigaction(.INT, &act, null);
    act.handler = .{ .handler = std.posix.SIG.IGN };
    std.posix.sigaction(.PIPE, &act, null);
}

/// SIGTERM and SIGINT no longer write anywhere: their pipe is about to close.
pub fn releaseStopSignals() void {
    stop_fd.store(-1, .release);
}

/// The files the helper may have open at once: two for each of the 1,024 connections its boundary
/// serves, with room for the forwards, the services and libkrun's own. It is the most macOS takes
/// for a process whose hard limit is none.
pub const open_files: u64 = 10240;

/// Raises the process's soft limit on open files to `open_files`, or to its hard limit when that
/// is lower; never lowers it. launchd starts a job with 256.
pub fn raiseOpenFiles() error{LimitFailed}!void {
    var limit: c.rlimit = undefined;
    if (c.getrlimit(.NOFILE, &limit) != 0) return error.LimitFailed;
    const want = @min(open_files, limit.max);
    if (limit.cur >= want) return;
    limit.cur = want;
    if (c.setrlimit(.NOFILE, &limit) != 0) return error.LimitFailed;
}

/// A pseudo-terminal for the guest's console: libkrun takes the slave end as hvc0, the helper
/// reads the master end.
pub const Pty = struct {
    master: Fd,
    slave: Fd,

    pub fn open() error{Unavailable}!Pty {
        var p: Pty = .{ .master = -1, .slave = -1 };
        if (openpty(&p.master, &p.slave, null, null, null) != 0) return error.Unavailable;
        for ([_]Fd{ p.master, p.slave }) |fd| _ = c.fcntl(fd, c.F.SETFD, @as(c_int, c.FD_CLOEXEC));
        return p;
    }

    pub fn close(p: *Pty) void {
        if (p.master >= 0) sys.close(p.master);
        if (p.slave >= 0) sys.close(p.slave);
        p.master = -1;
        p.slave = -1;
    }
};

const testing = std.testing;

fn noLibrary(_: [:0]const u8) bool {
    return false;
}

test "libkrun is the path given, else the environment's, else beside the program, else what dlopen finds" {
    var buf: sys.PathBuf = undefined;
    try testing.expectEqualStrings("/a/libkrun.dylib", try libkrunPath(&buf, "/a/libkrun.dylib", "/e/k.dylib", "/x/ravine-helper"));
    try testing.expectEqualStrings("/e/k.dylib", try libkrunPath(&buf, null, "/e/k.dylib", "/x/ravine-helper"));
    // A variable set to nothing counts as not set. With no library anywhere, `dlopen` is left
    // to find it: in the app bundle on a Mac, by its name on Linux.
    const last = if (is_darwin) "@executable_path/../Frameworks/libkrun.dylib" else "libkrun.so.1";
    try testing.expectEqualStrings(last, try libkrunPathWith(&buf, null, "", "/nowhere-at-all/ravine-helper", noLibrary));
    try testing.expectEqualStrings(last, try libkrunPathWith(&buf, null, null, null, noLibrary));
    // A real file beside the program is taken, under each name the library has there.
    const dir = try @import("helper_daemon").lock.TestDir.make();
    defer dir.remove();
    var exe_buf: sys.PathBuf = undefined;
    const exe = try sys.pathZ(&exe_buf, "{s}/ravine-helper", .{dir.path()});
    for (libkrun_names) |name| {
        var lib_buf: sys.PathBuf = undefined;
        const lib = try sys.pathZ(&lib_buf, "{s}/{s}", .{ dir.path(), name });
        const fd = try sys.open(lib, .write_create);
        sys.close(fd);
        defer sys.unlink(lib) catch |err| switch (err) {
            error.WriteFailed => {},
        };
        try testing.expectEqualStrings(lib, try libkrunPath(&buf, null, null, exe));
    }
}

/// A system whose only libkrun is the one the test names.
const OneLibrary = struct {
    var at: []const u8 = "";

    fn there(path: [:0]const u8) bool {
        return std.mem.eql(u8, path, at);
    }
};

test "on Linux libkrun is looked for in the lib beside the program's bin, then where the system keeps libraries" {
    if (is_darwin) return;
    var buf: sys.PathBuf = undefined;
    const exe = "/opt/ravine/bin/ravine-helper";
    for ([_][]const u8{
        "/opt/ravine/bin/libkrun.so",
        "/opt/ravine/bin/libkrun.so.1",
        "/opt/ravine/bin/../lib/libkrun.so",
        "/opt/ravine/bin/../lib/libkrun.so.1",
        "/usr/local/lib/libkrun.so",
        "/usr/local/lib64/libkrun.so.1",
        "/usr/lib/libkrun.so",
        "/usr/lib64/libkrun.so.1",
        "/usr/lib/" ++ @tagName(builtin.cpu.arch) ++ "-linux-gnu/libkrun.so.1",
    }) |path| {
        OneLibrary.at = path;
        try testing.expectEqualStrings(path, try libkrunPathWith(&buf, null, null, exe, OneLibrary.there));
    }
    // The one beside the program comes before the system's, and the name a build links against
    // before the loader's.
    try testing.expectEqualStrings("/opt/ravine/bin/libkrun.so", try libkrunPathWith(&buf, null, null, exe, struct {
        fn all(_: [:0]const u8) bool {
            return true;
        }
    }.all));
    // A program whose path is not known still finds the system's.
    OneLibrary.at = "/usr/lib/libkrun.so.1";
    try testing.expectEqualStrings("/usr/lib/libkrun.so.1", try libkrunPathWith(&buf, null, null, null, OneLibrary.there));
}

test "an asset is given, else from the environment, else beside the program" {
    var buf: sys.PathBuf = undefined;
    try testing.expectEqualStrings("/k/Image", try assetPath(&buf, "/k/Image", "/e/Image", "/x/ravine-helper", "../Resources/Image"));
    try testing.expectEqualStrings("/e/Image", try assetPath(&buf, null, "/e/Image", "/x/ravine-helper", "../Resources/Image"));
    try testing.expectEqualStrings("/x/../Resources/Image", try assetPath(&buf, null, "", "/x/ravine-helper", "../Resources/Image"));
    try testing.expectError(error.NotFound, assetPath(&buf, null, null, null, "gvproxy"));
    try testing.expectEqualStrings("/", dirOf("/ravine-helper"));
    try testing.expectEqualStrings(".", dirOf("ravine-helper"));
}

test "this program's own path names a file that exists" {
    var buf: sys.PathBuf = undefined;
    const p = try selfExePath(&buf);
    try testing.expect(p.len > 0 and p[0] == '/');
    const info = try sys.stat(p);
    switch (info.kind) {
        .file => {},
        .directory, .socket, .symlink, .other => return error.TestUnexpectedResult,
    }
}

test "a stop signal writes to the helper's pipe, and nothing once released" {
    var wake = try sys.Wake.init();
    defer wake.deinit();
    catchStopSignals(&wake);
    defer releaseStopSignals();
    try testing.expectEqual(@as(c_int, 0), c.raise(.TERM));
    var b: [4]u8 = undefined;
    try testing.expectEqual(@as(isize, 1), c.read(wake.read_fd, &b, b.len));
    releaseStopSignals();
    try testing.expectEqual(@as(c_int, 0), c.raise(.INT));
    try testing.expect(c.read(wake.read_fd, &b, b.len) < 0);
}

test "a console pty is two terminals the helper owns" {
    var p = try Pty.open();
    defer p.close();
    try testing.expectEqual(@as(c_int, 1), c.isatty(p.slave));
    try testing.expectEqual(@as(c_int, 1), c.isatty(p.master));
}
