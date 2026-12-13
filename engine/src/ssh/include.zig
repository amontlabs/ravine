//! The lines Ravine adds to the user's own SSH settings, with the user's yes: an `Include` of each
//! file of managed entries (`agent-programs-reach-every-computer`), the one of this machine's
//! computers and the one of the computers of the hosts the user registered (`multi-host-fleet`).
//! They go first in the file, since ssh takes the first value of an option and an `Include` inside
//! a `Host` or `Match` block is only conditional. Nothing else of the file is read as a setting or
//! changed: every other byte stays as it is.
//!
//! The file is the user's, and may be a link to one in a dotfiles repository. A link, a file that
//! is not a regular file, one that is not the user's, or one that others can write is never
//! rewritten: the rename would replace the link, or put the user's file where an attacker could
//! have changed it. The result of a refusal is said, and nothing is written.

const std = @import("std");
const io = @import("io");
const names = @import("names.zig");

const sys = io.sys;

/// The largest settings file read.
pub const config_max = 1 << 20;
/// The longest line of `Include`: its keyword, a space, and a path between quotes.
pub const line_max = names.path_max + 16;

/// Single-file Ravine SSH include written under `{data}/ssh/ravine.conf`.
pub const ravine_conf_name = "ravine.conf";
pub const local_conf_name = "config";
pub const remote_conf_name = "remote.conf";
pub const ravine_conf_header = "# Managed by Ravine. Do not edit.\n";
/// Header written into empty managed entry files (`ssh/config` and `ssh/remote.conf`).
pub const managed_header =
    \\# Written by Ravine. Ravine rewrites this file whenever a computer is made, changed or removed:
    \\# a change made here is lost. Your own settings go in your SSH config, after the include.
    \\
;

pub const EnsureError = error{
    BadPath,
    WriteFailed,
    NameTooLong,
    OutOfMemory,
};

pub const Error = error{
    /// The path of the include file is not one `names.zig` takes.
    BadPath,
    /// The settings file is a link, a directory or another file that is not a regular one.
    NotRegular,
    /// Another user owns it.
    NotYours,
    /// Group or others can write it.
    WritableByOthers,
    TooLarge,
    /// Another run holds the lock on the settings.
    Busy,
    /// A `Host` line of the settings names one of the computers: the include would take its name.
    AliasCollision,
    OutOfMemory,
    ReadFailed,
    WriteFailed,
    NameTooLong,
};

/// Where the include line stands in the settings file.
pub const State = enum {
    /// The file is not there, or does not hold the line.
    absent,
    /// The line is the first setting of the file: it applies to every host.
    first,
    /// The line is in the file, after another setting, inside or after a `Host` or `Match`.
    misplaced,
};

/// The line, `Include "<path>"`, in `buf`.
pub fn lineOf(buf: *[line_max]u8, include_path: []const u8) error{BadPath}![]const u8 {
    if (!names.validPath(include_path)) return error.BadPath;
    return std.fmt.bufPrint(buf, "Include \"{s}\"", .{include_path}) catch |err| switch (err) {
        error.NoSpaceLeft => error.BadPath,
    };
}

/// What `text` says of `line`: the first line that is neither blank nor a comment decides.
pub fn stateIn(text: []const u8, line: []const u8) State {
    return stateAmong(text, line, &.{line});
}

/// What `text` says of `line` when every line in `leading` may stand ahead of it at the top of
/// the file before any other setting (for example, `Include ".../ssh/config"` followed by
/// `Include ".../ssh/remote.conf"`). Any other non-blank, non-comment line ahead of `line` makes
/// it `.misplaced`.
pub fn stateAmong(text: []const u8, line: []const u8, leading: []const []const u8) State {
    var other_before = false;
    var found = false;
    var at_top = false;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const l = std.mem.trim(u8, raw, " \t\r");
        if (l.len == 0 or l[0] == '#') continue;
        if (std.mem.eql(u8, l, line)) {
            if (!found and !other_before) at_top = true;
            found = true;
            continue;
        }
        if (!isAny(l, leading)) other_before = true;
    }
    if (!found) return .absent;
    return if (at_top) .first else .misplaced;
}

/// The most include lines installed at once.
pub const includes_max = 4;

/// Whether `lines`, in their order, are the first settings of `text`: nothing but blank lines
/// and comments stands before them or between them.
fn leads(text: []const u8, lines: []const []const u8) bool {
    var at: usize = 0;
    var all = std.mem.splitScalar(u8, text, '\n');
    while (all.next()) |raw| {
        if (at == lines.len) return true;
        const l = std.mem.trim(u8, raw, " \t\r");
        if (l.len == 0 or l[0] == '#') continue;
        if (!std.mem.eql(u8, l, lines[at])) return false;
        at += 1;
    }
    return at == lines.len;
}

/// Whether `text` holds one of `lines` as a line of its own.
fn holdsAny(text: []const u8, lines: []const []const u8) bool {
    var all = std.mem.splitScalar(u8, text, '\n');
    while (all.next()) |raw| {
        if (isAny(std.mem.trim(u8, raw, " \t\r"), lines)) return true;
    }
    return false;
}

fn isAny(line: []const u8, lines: []const []const u8) bool {
    for (lines) |l| {
        if (std.mem.eql(u8, line, l)) return true;
    }
    return false;
}

/// `text` with `lines` first, in their order: every other copy of each removed, every other byte
/// kept.
fn withFirst(out: *std.Io.Writer, text: []const u8, lines: []const []const u8) std.Io.Writer.Error!void {
    for (lines) |line| try out.print("{s}\n", .{line});
    try copyWithout(out, text, lines);
}

fn copyWithout(out: *std.Io.Writer, text: []const u8, lines: []const []const u8) std.Io.Writer.Error!void {
    var at: usize = 0;
    while (at < text.len) {
        const end = if (std.mem.indexOfScalarPos(u8, text, at, '\n')) |n| n + 1 else text.len;
        const raw = text[at..end];
        if (!isAny(std.mem.trim(u8, raw, " \t\r\n"), lines)) try out.writeAll(raw);
        at = end;
    }
}

/// The settings file as it was read.
const Loaded = struct {
    text: []u8,
    /// Its permissions, which a rewrite keeps.
    mode: u32,
};

/// What a read of the settings is for. Looking at them follows a link, which a dotfiles manager
/// makes of them, to the file it names; that file may be root's, as in a store no one writes.
/// Rewriting them never does: the rename would replace the link, so a link is refused.
const Access = enum { look, rewrite };

/// Opens `config` and reads it through the descriptor it opened, so that what was checked is
/// what was read: a regular file, the user's (and for a look, root's), and no one else's to
/// write. The file itself is never opened through a link. Null when it is not there.
fn readConfig(gpa: std.mem.Allocator, config: [:0]const u8, access: Access) Error!?Loaded {
    var real_buf: sys.PathBuf = undefined;
    const path: [:0]const u8 = switch (access) {
        .rewrite => config,
        .look => blk: {
            var resolved_buf: [sys.path_max]u8 = undefined;
            const resolved = sys.realpath(config, &resolved_buf) catch |err| switch (err) {
                error.NotFound => return null,
                error.AccessDenied, error.OpenFailed, error.AlreadyExists => return error.ReadFailed,
                error.NameTooLong => return error.NameTooLong,
            };
            break :blk sys.pathZ(&real_buf, "{s}", .{resolved}) catch return error.NameTooLong;
        },
    };
    const fd = sys.open(path, .read) catch |err| switch (err) {
        error.NotFound => return null,
        error.NameTooLong => return error.NameTooLong,
        // Opening refuses a link and anything that is not a regular file the same way as a file
        // it may not read: what it is says which.
        error.AccessDenied, error.OpenFailed, error.AlreadyExists => {
            const info = sys.stat(path) catch return error.ReadFailed;
            return switch (info.kind) {
                .file => error.ReadFailed,
                .symlink, .directory, .socket, .other => error.NotRegular,
            };
        },
    };
    defer sys.close(fd);
    const info = sys.fstat(fd) catch return error.ReadFailed;
    switch (info.kind) {
        .file => {},
        .symlink, .directory, .socket, .other => return error.NotRegular,
    }
    const yours = info.uid == sys.geteuid() or (access == .look and info.uid == 0);
    if (!yours) return error.NotYours;
    if (info.mode & 0o022 != 0) return error.WritableByOthers;
    if (info.size > config_max) return error.TooLarge;
    const size: usize = @intCast(info.size);
    const text = try gpa.alloc(u8, size);
    errdefer gpa.free(text);
    const n = sys.readFull(fd, text) catch return error.ReadFailed;
    if (n != size) return error.ReadFailed;
    return .{ .text = text, .mode = info.mode & 0o777 };
}

/// Where the include line of `include_path` stands in the settings file `config`.
pub fn state(gpa: std.mem.Allocator, config: [:0]const u8, include_path: []const u8) Error!State {
    var line_buf: [line_max]u8 = undefined;
    const line = try lineOf(&line_buf, include_path);
    const loaded = (try readConfig(gpa, config, .look)) orelse return .absent;
    defer gpa.free(loaded.text);
    return stateIn(loaded.text, line);
}

/// Where Ravine's local and remote include lines stand in the user's SSH settings file `config`.
pub const PairState = struct {
    local: State,
    remote: State,
};

/// Reads `config` once and reports where both `local_path` (`{data}/ssh/config`) and
/// `remote_path` (`{data}/ssh/remote.conf`) stand. Both are `.first` when they appear at the top
/// of the file in either order with only blank lines or comments before or between them.
pub fn pairState(gpa: std.mem.Allocator, config: [:0]const u8, local_path: []const u8, remote_path: []const u8) Error!PairState {
    var local_buf: [line_max]u8 = undefined;
    const local_line = try lineOf(&local_buf, local_path);
    var remote_buf: [line_max]u8 = undefined;
    const remote_line = try lineOf(&remote_buf, remote_path);
    const loaded = (try readConfig(gpa, config, .look)) orelse return .{ .local = .absent, .remote = .absent };
    defer gpa.free(loaded.text);
    const leading = [_][]const u8{ local_line, remote_line };
    return .{
        .local = stateAmong(loaded.text, local_line, &leading),
        .remote = stateAmong(loaded.text, remote_line, &leading),
    };
}

/// Unified Ravine SSH include status (`ravine.conf` or legacy `config` + `remote.conf`).
pub const RavineState = struct {
    state: State,
    /// True when the user's SSH config path itself is a symlink (checked via `lstat`).
    is_symlink: bool,
    /// The single `Include "<data>/ssh/ravine.conf"` line to add or paste; owned by caller.
    include_line: []u8,
    /// Absolute path `<data>/ssh/ravine.conf`; owned by caller.
    ravine_conf_path: []u8,
    /// Effective state of local entries (`.first` when `ravine.conf` is `.first`).
    local: State,
    /// Effective state of remote entries (`.first` when `ravine.conf` is `.first`).
    remote: State,

    pub fn deinit(self: *RavineState, gpa: std.mem.Allocator) void {
        gpa.free(self.include_line);
        gpa.free(self.ravine_conf_path);
    }
};

fn betterState(a: State, b: State) State {
    return switch (a) {
        .first => .first,
        .misplaced => switch (b) {
            .first => .first,
            .misplaced, .absent => .misplaced,
        },
        .absent => b,
    };
}

fn countExactLine(text: []const u8, line: []const u8) usize {
    var n: usize = 0;
    var all = std.mem.splitScalar(u8, text, '\n');
    while (all.next()) |raw| {
        if (std.mem.eql(u8, std.mem.trim(u8, raw, " \t\r"), line)) n += 1;
    }
    return n;
}

/// Ensures `{data_dir}/ssh/config` and `{data_dir}/ssh/remote.conf` exist (with the managed header
/// when missing) and atomically writes `{data_dir}/ssh/ravine.conf` including both.
pub fn ensureRavineConf(gpa: std.mem.Allocator, data_dir: []const u8) EnsureError!void {
    const trimmed = std.mem.trimEnd(u8, data_dir, "/");
    var local_buf: sys.PathBuf = undefined;
    const local_path = sys.pathZ(&local_buf, "{s}/ssh/{s}", .{ trimmed, local_conf_name }) catch return error.NameTooLong;
    var remote_buf: sys.PathBuf = undefined;
    const remote_path = sys.pathZ(&remote_buf, "{s}/ssh/{s}", .{ trimmed, remote_conf_name }) catch return error.NameTooLong;
    var ravine_buf: sys.PathBuf = undefined;
    const ravine_path = sys.pathZ(&ravine_buf, "{s}/ssh/{s}", .{ trimmed, ravine_conf_name }) catch return error.NameTooLong;

    if (!names.validPath(local_path) or !names.validPath(remote_path) or !names.validPath(ravine_path)) {
        return error.BadPath;
    }

    var data_buf: sys.PathBuf = undefined;
    const data_z = sys.pathZ(&data_buf, "{s}", .{trimmed}) catch return error.NameTooLong;
    sys.mkdirPrivate(data_z) catch return error.WriteFailed;
    var ssh_dir_buf: sys.PathBuf = undefined;
    const ssh_dir = sys.pathZ(&ssh_dir_buf, "{s}/ssh", .{trimmed}) catch return error.NameTooLong;
    sys.mkdirPrivate(ssh_dir) catch return error.WriteFailed;

    switch (try sys.writeFileNew(ssh_dir, local_conf_name, managed_header)) {
        .written, .kept => {},
    }
    switch (try sys.writeFileNew(ssh_dir, remote_conf_name, managed_header)) {
        .written, .kept => {},
    }

    const body = try std.fmt.allocPrint(
        gpa,
        ravine_conf_header ++ "Include \"{s}\"\nInclude \"{s}\"\n",
        .{ local_path, remote_path },
    );
    defer gpa.free(body);
    try sys.writeFileAtomic(ssh_dir, ravine_conf_name, body);
}

/// Checks whether `user_ssh_config` is a symlink (`lstat`) and where Ravine's include stands:
/// single-line `Include "<data>/ssh/ravine.conf"` or legacy two-line `config` + `remote.conf`.
pub fn ravineState(gpa: std.mem.Allocator, user_ssh_config: [:0]const u8, data_dir: []const u8) Error!RavineState {
    const trimmed = std.mem.trimEnd(u8, data_dir, "/");
    var ravine_path_buf: sys.PathBuf = undefined;
    const ravine_path = sys.pathZ(&ravine_path_buf, "{s}/ssh/{s}", .{ trimmed, ravine_conf_name }) catch return error.NameTooLong;
    var local_path_buf: sys.PathBuf = undefined;
    const local_path = sys.pathZ(&local_path_buf, "{s}/ssh/{s}", .{ trimmed, local_conf_name }) catch return error.NameTooLong;
    var remote_path_buf: sys.PathBuf = undefined;
    const remote_path = sys.pathZ(&remote_path_buf, "{s}/ssh/{s}", .{ trimmed, remote_conf_name }) catch return error.NameTooLong;

    var ravine_line_buf: [line_max]u8 = undefined;
    const ravine_line = try lineOf(&ravine_line_buf, ravine_path);
    var local_line_buf: [line_max]u8 = undefined;
    const local_line = try lineOf(&local_line_buf, local_path);
    var remote_line_buf: [line_max]u8 = undefined;
    const remote_line = try lineOf(&remote_line_buf, remote_path);

    const is_symlink: bool = if (sys.stat(user_ssh_config)) |info| switch (info.kind) {
        .symlink => true,
        .file, .directory, .socket, .other => false,
    } else |err| switch (err) {
        error.NotFound => false,
        error.NameTooLong => return error.NameTooLong,
        error.AccessDenied, error.OpenFailed, error.AlreadyExists => return error.ReadFailed,
    };

    const include_line_copy = try gpa.dupe(u8, ravine_line);
    errdefer gpa.free(include_line_copy);
    const ravine_conf_copy = try gpa.dupe(u8, ravine_path);
    errdefer gpa.free(ravine_conf_copy);

    const loaded = (try readConfig(gpa, user_ssh_config, .look)) orelse return .{
        .state = .absent,
        .is_symlink = is_symlink,
        .include_line = include_line_copy,
        .ravine_conf_path = ravine_conf_copy,
        .local = .absent,
        .remote = .absent,
    };
    defer gpa.free(loaded.text);

    const leading = [_][]const u8{ ravine_line, local_line, remote_line };
    const r_state = stateAmong(loaded.text, ravine_line, &leading);
    const l_state = stateAmong(loaded.text, local_line, &leading);
    const rem_state = stateAmong(loaded.text, remote_line, &leading);

    if (r_state == .first or (l_state == .first and rem_state == .first)) {
        return .{
            .state = .first,
            .is_symlink = is_symlink,
            .include_line = include_line_copy,
            .ravine_conf_path = ravine_conf_copy,
            .local = .first,
            .remote = .first,
        };
    }
    if (r_state == .misplaced) {
        return .{
            .state = .misplaced,
            .is_symlink = is_symlink,
            .include_line = include_line_copy,
            .ravine_conf_path = ravine_conf_copy,
            .local = betterState(l_state, .misplaced),
            .remote = betterState(rem_state, .misplaced),
        };
    }
    const combined: State = if (l_state == .misplaced or rem_state == .misplaced) .misplaced else .absent;
    return .{
        .state = combined,
        .is_symlink = is_symlink,
        .include_line = include_line_copy,
        .ravine_conf_path = ravine_conf_copy,
        .local = l_state,
        .remote = rem_state,
    };
}

// ---------------------------------------------------------------------------------------------
// Names that a computer would take from the user's settings
// ---------------------------------------------------------------------------------------------

/// Whether the ssh pattern `pattern` (`*` and `?`) matches `name`, ignoring case.
fn globMatch(pattern: []const u8, name: []const u8) bool {
    var p: usize = 0;
    var n: usize = 0;
    var star: ?usize = null;
    var mark: usize = 0;
    while (n < name.len) {
        if (p < pattern.len and pattern[p] == '*') {
            star = p;
            mark = n;
            p += 1;
        } else if (p < pattern.len and (pattern[p] == '?' or std.ascii.toLower(pattern[p]) == std.ascii.toLower(name[n]))) {
            p += 1;
            n += 1;
        } else if (star) |sp| {
            p = sp + 1;
            mark += 1;
            n = mark;
        } else return false;
    }
    while (p < pattern.len and pattern[p] == '*') p += 1;
    return p == pattern.len;
}

/// Whether the pattern list item `item` (already without quotes) takes the place of `name`: a
/// pattern that names it or a set of hosts that holds it. A negated pattern excludes, and the
/// pattern that holds every host takes the place of none in particular.
fn takesPlaceOf(item: []const u8, name: []const u8) bool {
    if (item.len == 0 or item[0] == '!') return false;
    if (std.mem.eql(u8, item, "*")) return false;
    return globMatch(item, name);
}

/// The words of a settings line, split at spaces, tabs and `=`, with the quotes taken off.
const LineWords = struct {
    rest: []const u8,

    fn next(self: *LineWords) ?[]const u8 {
        const trimmed = std.mem.trimStart(u8, self.rest, " \t=");
        if (trimmed.len == 0) return null;
        if (trimmed[0] == '"') {
            const close = std.mem.indexOfScalarPos(u8, trimmed, 1, '"') orelse trimmed.len;
            self.rest = if (close < trimmed.len) trimmed[close + 1 ..] else "";
            return trimmed[1..close];
        }
        const end = std.mem.indexOfAny(u8, trimmed, " \t=") orelse trimmed.len;
        self.rest = trimmed[end..];
        return trimmed[0..end];
    }
};

/// Whether a `Match` criterion takes an argument.
fn criterionTakesArgument(name: []const u8) bool {
    const none = [_][]const u8{ "all", "canonical", "final", "!all", "!canonical", "!final" };
    for (none) |n| {
        if (std.ascii.eqlIgnoreCase(name, n)) return false;
    }
    return true;
}

/// Whether the line of settings `raw` takes the place of `name`: a `Host` line with a pattern
/// that holds it, or a `Match` line with a `host` or `originalhost` criterion that does.
fn lineTakesPlaceOf(raw: []const u8, name: []const u8) bool {
    var line = std.mem.trim(u8, raw, " \t\r");
    if (line.len == 0 or line[0] == '#') return false;
    var it: LineWords = .{ .rest = line };
    const keyword = it.next() orelse return false;
    if (std.ascii.eqlIgnoreCase(keyword, "host")) {
        while (it.next()) |item| {
            if (takesPlaceOf(item, name)) return true;
        }
        return false;
    }
    if (!std.ascii.eqlIgnoreCase(keyword, "match")) return false;
    while (it.next()) |criterion| {
        if (!criterionTakesArgument(criterion)) continue;
        const argument = it.next() orelse return false;
        const is_host = std.ascii.eqlIgnoreCase(criterion, "host") or std.ascii.eqlIgnoreCase(criterion, "originalhost");
        if (!is_host) continue;
        var patterns = std.mem.splitScalar(u8, argument, ',');
        while (patterns.next()) |item| {
            if (takesPlaceOf(item, name)) return true;
        }
    }
    line = "";
    return false;
}

/// The place in `aliases` of the first name that a `Host` or `Match host` line of the user's
/// settings `text` takes the place of. A computer with that name would answer `ssh <name>` in
/// place of the host the user has set up under it: it is refused, not shadowed. A file the
/// settings include is not read.
pub fn findCollision(text: []const u8, aliases: []const []const u8) ?usize {
    for (aliases, 0..) |name, i| {
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |raw| {
            if (lineTakesPlaceOf(raw, name)) return i;
        }
    }
    return null;
}

/// Refuses when a line of the settings file `config` takes the place of one of `aliases`. A file
/// that is not there takes no place.
pub fn checkAliases(gpa: std.mem.Allocator, config: [:0]const u8, aliases: []const []const u8) Error!void {
    const loaded = (try readConfig(gpa, config, .look)) orelse return;
    defer gpa.free(loaded.text);
    if (findCollision(loaded.text, aliases) != null) return error.AliasCollision;
}

// ---------------------------------------------------------------------------------------------
// Writing the line
// ---------------------------------------------------------------------------------------------

const lock_name = ".ravine-config.lock";

/// The lock that keeps two runs from rewriting the settings at once, held for the whole of a read,
/// a change and a rename. A run that finds it taken stops: it never waits, and never writes over
/// the other's result. The file stays where it is when a run ends: one that was removed while held
/// would let a run that opened it before, and one that makes it again, each hold a lock.
const Lock = struct {
    fd: sys.Fd,

    fn take(ssh_dir: [:0]const u8) Error!Lock {
        var path_buf: sys.PathBuf = undefined;
        const path = sys.pathZ(&path_buf, "{s}/{s}", .{ ssh_dir, lock_name }) catch return error.NameTooLong;
        const fd = sys.open(path, .read_write_create) catch |err| switch (err) {
            error.NameTooLong => return error.NameTooLong,
            error.NotFound, error.AccessDenied, error.OpenFailed, error.AlreadyExists => return error.WriteFailed,
        };
        errdefer sys.close(fd);
        sys.lockExclusive(fd) catch |err| switch (err) {
            error.AlreadyLocked => return error.Busy,
            error.LockFailed => return error.WriteFailed,
        };
        return .{ .fd = fd };
    }

    /// Lets go: closing the descriptor releases the lock.
    fn release(self: *Lock) void {
        sys.close(self.fd);
    }
};

/// Writes `bytes` as `name` in `dir` in place of any file there, with `mode`: a new file beside
/// it under a name of its own, flushed, then renamed over it, then the directory flushed.
fn replaceKeeping(dir: [:0]const u8, name: []const u8, bytes: []const u8, mode: u32) Error!void {
    var tmp_name_buf: [96]u8 = undefined;
    const tmp_name = sys.uniqueName(&tmp_name_buf, ".ravine-new-") catch |err| switch (err) {
        error.EntropyFailed => return error.WriteFailed,
        error.NameTooLong => return error.NameTooLong,
    };
    var tmp_buf: sys.PathBuf = undefined;
    var dst_buf: sys.PathBuf = undefined;
    const tmp = sys.pathZ(&tmp_buf, "{s}/{s}", .{ dir, tmp_name }) catch return error.NameTooLong;
    const dst = sys.pathZ(&dst_buf, "{s}/{s}", .{ dir, name }) catch return error.NameTooLong;
    const fd = sys.open(tmp, .create_exclusive) catch |err| switch (err) {
        error.NameTooLong => return error.NameTooLong,
        error.NotFound, error.AccessDenied, error.OpenFailed, error.AlreadyExists => return error.WriteFailed,
    };
    var closed = false;
    errdefer {
        if (!closed) sys.close(fd);
        sys.unlink(tmp) catch |err| switch (err) {
            // The write failed and says so; the new file left beside the old one is never read.
            error.WriteFailed => {},
        };
    }
    try writeAndFlush(fd, bytes);
    sys.close(fd);
    closed = true;
    sys.chmod(tmp, @intCast(mode)) catch return error.WriteFailed;
    sys.rename(tmp, dst) catch return error.WriteFailed;
    sys.flushDir(dir) catch return error.WriteFailed;
}

fn writeAndFlush(fd: sys.Fd, bytes: []const u8) Error!void {
    sys.writeAll(fd, bytes) catch return error.WriteFailed;
    sys.flush(fd) catch return error.WriteFailed;
}

/// The include lines of `include_paths`, each in its buffer.
const Lines = struct {
    bufs: [includes_max][line_max]u8 = undefined,
    lines: [includes_max][]const u8 = undefined,
    len: usize = 0,

    fn of(self: *Lines, include_paths: []const []const u8) error{BadPath}![]const []const u8 {
        if (include_paths.len == 0 or include_paths.len > includes_max) return error.BadPath;
        for (include_paths, 0..) |path, i| {
            self.lines[i] = try lineOf(&self.bufs[i], path);
            // One file included twice is one line, and no order of two.
            for (self.lines[0..i]) |earlier| {
                if (std.mem.eql(u8, earlier, self.lines[i])) return error.BadPath;
            }
        }
        self.len = include_paths.len;
        return self.lines[0..self.len];
    }
};

/// Makes the include line the first setting of the settings file `config_name` in `ssh_dir`,
/// as `installAll` does for several.
pub fn install(gpa: std.mem.Allocator, ssh_dir: [:0]const u8, config_name: []const u8, include_path: []const u8, aliases: []const []const u8) Error!bool {
    return installAll(gpa, ssh_dir, config_name, &.{include_path}, aliases);
}

/// Makes the include lines of `include_paths`, in their order, the first settings of the
/// settings file `config_name` in `ssh_dir`, which is made, private to the user, when it is not
/// there. Refused when a line of the file takes the place of one of `aliases`. Written whole by
/// one rename, with the permissions the file had (`0600` for a new one), under a lock. Returns
/// whether the file changed.
pub fn installAll(gpa: std.mem.Allocator, ssh_dir: [:0]const u8, config_name: []const u8, include_paths: []const []const u8, aliases: []const []const u8) Error!bool {
    if (!names.validFileName(config_name)) return error.BadPath;
    var held: Lines = .{};
    const lines = try held.of(include_paths);
    sys.mkdirPrivate(ssh_dir) catch |err| switch (err) {
        error.WriteFailed => return error.WriteFailed,
    };
    var lock = try Lock.take(ssh_dir);
    defer lock.release();
    var config_buf: sys.PathBuf = undefined;
    const config = sys.pathZ(&config_buf, "{s}/{s}", .{ ssh_dir, config_name }) catch return error.NameTooLong;
    const loaded = try readConfig(gpa, config, .rewrite);
    defer if (loaded) |l| gpa.free(l.text);
    const text: []const u8 = if (loaded) |l| l.text else "";
    if (findCollision(text, aliases) != null) return error.AliasCollision;
    if (leads(text, lines)) return false;
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    withFirst(&out.writer, text, lines) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
    };
    try replaceKeeping(ssh_dir, config_name, out.written(), if (loaded) |l| l.mode & 0o644 else 0o600);
    return true;
}

/// Removes every copy of the include line from the settings file, as `uninstallAll` does for
/// several.
pub fn uninstall(gpa: std.mem.Allocator, ssh_dir: [:0]const u8, config_name: []const u8, include_path: []const u8) Error!bool {
    return uninstallAll(gpa, ssh_dir, config_name, &.{include_path});
}

/// Removes every copy of the include lines of `include_paths` from the settings file, and
/// nothing else, under the same lock. Returns whether the file changed.
pub fn uninstallAll(gpa: std.mem.Allocator, ssh_dir: [:0]const u8, config_name: []const u8, include_paths: []const []const u8) Error!bool {
    if (!names.validFileName(config_name)) return error.BadPath;
    var held: Lines = .{};
    const lines = try held.of(include_paths);
    var config_buf: sys.PathBuf = undefined;
    const config = sys.pathZ(&config_buf, "{s}/{s}", .{ ssh_dir, config_name }) catch return error.NameTooLong;
    // Nothing to take the lines out of when there is no directory.
    _ = sys.stat(ssh_dir) catch |err| switch (err) {
        error.NotFound => return false,
        error.AccessDenied, error.OpenFailed, error.AlreadyExists => return error.ReadFailed,
        error.NameTooLong => return error.NameTooLong,
    };
    var lock = try Lock.take(ssh_dir);
    defer lock.release();
    const loaded = (try readConfig(gpa, config, .rewrite)) orelse return false;
    defer gpa.free(loaded.text);
    if (!holdsAny(loaded.text, lines)) return false;
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    copyWithout(&out.writer, loaded.text, lines) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
    };
    try replaceKeeping(ssh_dir, config_name, out.written(), loaded.mode & 0o644);
    return true;
}

/// Splits a full SSH config path into its directory and file name.
fn splitConfigPath(dir_buf: *sys.PathBuf, user_ssh_config: [:0]const u8) Error!struct { dir: [:0]const u8, name: []const u8 } {
    const dir_slice = std.fs.path.dirname(user_ssh_config) orelse return error.BadPath;
    const name = std.fs.path.basename(user_ssh_config);
    if (!names.validFileName(name)) return error.BadPath;
    const dir = sys.pathZ(dir_buf, "{s}", .{dir_slice}) catch return error.NameTooLong;
    return .{ .dir = dir, .name = name };
}

/// Appends every non-wildcard, non-negated alias from `Host` lines in a managed Ravine SSH
/// config file (`{data}/ssh/config` or `{data}/ssh/remote.conf`) to `out`. Slices point into
/// `managed_text`, which must outlive `out`.
fn collectManagedAliases(gpa: std.mem.Allocator, out: *std.ArrayList([]const u8), managed_text: []const u8) error{OutOfMemory}!void {
    var lines = std.mem.splitScalar(u8, managed_text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        var it: LineWords = .{ .rest = line };
        const keyword = it.next() orelse continue;
        if (!std.ascii.eqlIgnoreCase(keyword, "host")) continue;
        while (it.next()) |item| {
            if (item.len == 0 or item[0] == '!' or std.mem.eql(u8, item, "*")) continue;
            try out.append(gpa, item);
        }
    }
}

/// Ensures `{data_dir}/ssh/ravine.conf` (plus `config` and `remote.conf`), installs ONE line
/// `Include "<data_dir>/ssh/ravine.conf"` at the top of `user_ssh_config`, and removes any
/// redundant legacy `config` / `remote.conf` include lines for the same `data_dir` in the same
/// atomic rewrite. Refuses symlinks with `error.NotRegular`, and refuses with
/// `error.AliasCollision` when a `Host` or `Match host` line in `user_ssh_config` collides with
/// a managed computer alias in `{data_dir}/ssh/config` or `{data_dir}/ssh/remote.conf`. Returns
/// whether the file changed.
pub fn installRavine(gpa: std.mem.Allocator, user_ssh_config: [:0]const u8, data_dir: []const u8) Error!bool {
    var dir_buf: sys.PathBuf = undefined;
    const split = try splitConfigPath(&dir_buf, user_ssh_config);

    const trimmed = std.mem.trimEnd(u8, data_dir, "/");
    var ravine_path_buf: sys.PathBuf = undefined;
    const ravine_path = sys.pathZ(&ravine_path_buf, "{s}/ssh/{s}", .{ trimmed, ravine_conf_name }) catch return error.NameTooLong;
    var local_path_buf: sys.PathBuf = undefined;
    const local_path = sys.pathZ(&local_path_buf, "{s}/ssh/{s}", .{ trimmed, local_conf_name }) catch return error.NameTooLong;
    var remote_path_buf: sys.PathBuf = undefined;
    const remote_path = sys.pathZ(&remote_path_buf, "{s}/ssh/{s}", .{ trimmed, remote_conf_name }) catch return error.NameTooLong;

    var ravine_line_buf: [line_max]u8 = undefined;
    const ravine_line = try lineOf(&ravine_line_buf, ravine_path);
    var local_line_buf: [line_max]u8 = undefined;
    const local_line = try lineOf(&local_line_buf, local_path);
    var remote_line_buf: [line_max]u8 = undefined;
    const remote_line = try lineOf(&remote_line_buf, remote_path);

    try ensureRavineConf(gpa, data_dir);

    sys.mkdirPrivate(split.dir) catch |err| switch (err) {
        error.WriteFailed => return error.WriteFailed,
    };
    var lock = try Lock.take(split.dir);
    defer lock.release();

    const loaded = try readConfig(gpa, user_ssh_config, .rewrite);
    defer if (loaded) |l| gpa.free(l.text);
    const text: []const u8 = if (loaded) |l| l.text else "";

    // Check managed computer aliases from `{data}/ssh/config` and `{data}/ssh/remote.conf`
    // against `user_ssh_config` before rewriting, so installing the include never shadows a
    // user's existing `Host` block.
    const local_loaded = try readConfig(gpa, local_path, .look);
    defer if (local_loaded) |l| gpa.free(l.text);
    const remote_loaded = try readConfig(gpa, remote_path, .look);
    defer if (remote_loaded) |l| gpa.free(l.text);
    var managed_aliases: std.ArrayList([]const u8) = .empty;
    defer managed_aliases.deinit(gpa);
    if (local_loaded) |l| try collectManagedAliases(gpa, &managed_aliases, l.text);
    if (remote_loaded) |l| try collectManagedAliases(gpa, &managed_aliases, l.text);
    if (findCollision(text, managed_aliases.items) != null) return error.AliasCollision;

    const legacy = [_][]const u8{ local_line, remote_line };
    if (leads(text, &.{ravine_line}) and countExactLine(text, ravine_line) == 1 and !holdsAny(text, &legacy)) {
        return false;
    }

    const all_managed = [_][]const u8{ ravine_line, local_line, remote_line };
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    out.writer.print("{s}\n", .{ravine_line}) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
    };
    copyWithout(&out.writer, text, &all_managed) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
    };
    try replaceKeeping(split.dir, split.name, out.written(), if (loaded) |l| l.mode & 0o644 else 0o600);
    return true;
}

/// Removes `Include "<data_dir>/ssh/ravine.conf"` and any legacy `config` / `remote.conf` include
/// lines for `data_dir` from `user_ssh_config`. Refuses symlinks with `error.NotRegular`.
pub fn uninstallRavine(gpa: std.mem.Allocator, user_ssh_config: [:0]const u8, data_dir: []const u8) Error!bool {
    var dir_buf: sys.PathBuf = undefined;
    const split = try splitConfigPath(&dir_buf, user_ssh_config);

    const trimmed = std.mem.trimEnd(u8, data_dir, "/");
    var ravine_path_buf: sys.PathBuf = undefined;
    const ravine_path = sys.pathZ(&ravine_path_buf, "{s}/ssh/{s}", .{ trimmed, ravine_conf_name }) catch return error.NameTooLong;
    var local_path_buf: sys.PathBuf = undefined;
    const local_path = sys.pathZ(&local_path_buf, "{s}/ssh/{s}", .{ trimmed, local_conf_name }) catch return error.NameTooLong;
    var remote_path_buf: sys.PathBuf = undefined;
    const remote_path = sys.pathZ(&remote_path_buf, "{s}/ssh/{s}", .{ trimmed, remote_conf_name }) catch return error.NameTooLong;

    return uninstallAll(gpa, split.dir, split.name, &.{ ravine_path, local_path, remote_path });
}

const testing = std.testing;
const testdir = @import("testdir.zig");

const inc = "/Users/me/Library/Application Support/Ravine/ssh/ravine.conf";
const inc_line = "Include \"" ++ inc ++ "\"";

fn writeFile(path: [:0]const u8, bytes: []const u8, mode: u32) !void {
    const fd = try sys.open(path, .write_create);
    defer sys.close(fd);
    try sys.writeAll(fd, bytes);
    try sys.chmod(path, @intCast(mode));
}

fn readAll(path: [:0]const u8) ![]u8 {
    return sys.readFileAlloc(testing.allocator, path, 1 << 16);
}

test "the line is found first only when no other setting stands before it" {
    try testing.expectEqual(State.absent, stateIn("", inc_line));
    try testing.expectEqual(State.absent, stateIn("Host a\n  User x\n", inc_line));
    try testing.expectEqual(State.first, stateIn(inc_line ++ "\nHost a\n", inc_line));
    try testing.expectEqual(State.first, stateIn("# note\n\n  " ++ inc_line ++ "  \r\nHost a\n", inc_line));
    try testing.expectEqual(State.misplaced, stateIn("Host a\n" ++ inc_line ++ "\n", inc_line));
    try testing.expectEqual(State.misplaced, stateIn("Include other\n" ++ inc_line ++ "\n", inc_line));
    // A commented copy is no copy.
    try testing.expectEqual(State.absent, stateIn("# " ++ inc_line ++ "\n", inc_line));
    // Another path is another line.
    try testing.expectEqual(State.absent, stateIn("Include \"/other\"\n", inc_line));
}

test "pairState reports both local and remote includes as first when they lead the file" {
    var td = try testdir.make();
    defer td.remove();
    var dir_buf: sys.PathBuf = undefined;
    const dir = try sys.pathZ(&dir_buf, "{s}/.ssh", .{td.path()});
    try sys.mkdirPrivate(dir);
    var file_buf: sys.PathBuf = undefined;
    const file = try sys.pathZ(&file_buf, "{s}/config", .{dir});

    const local = "/Users/me/Library/Application Support/Ravine/ssh/config";
    const remote = "/Users/me/Library/Application Support/Ravine/ssh/remote.conf";
    try testing.expectEqual(PairState{ .local = .absent, .remote = .absent }, try pairState(testing.allocator, file, local, remote));

    try testing.expect(try installAll(testing.allocator, dir, "config", &.{ local, remote }, &.{}));
    try testing.expectEqual(PairState{ .local = .first, .remote = .first }, try pairState(testing.allocator, file, local, remote));

    // Only the local include installed: remote is absent.
    try writeFile(file, "Include \"" ++ local ++ "\"\nHost prod\n", 0o600);
    try testing.expectEqual(PairState{ .local = .first, .remote = .absent }, try pairState(testing.allocator, file, local, remote));

    // Remote include placed inside a Host block is misplaced, not active.
    try writeFile(file, "Include \"" ++ local ++ "\"\nHost prod\n  Include \"" ++ remote ++ "\"\n", 0o600);
    try testing.expectEqual(PairState{ .local = .first, .remote = .misplaced }, try pairState(testing.allocator, file, local, remote));
}

test "the include line is put first and every other byte stays" {
    var td = try testdir.make();
    defer td.remove();
    var dir_buf: sys.PathBuf = undefined;
    const dir = try sys.pathZ(&dir_buf, "{s}/.ssh", .{td.path()});
    var file_buf: sys.PathBuf = undefined;
    const file = try sys.pathZ(&file_buf, "{s}/config", .{dir});

    // No file, no directory: both are made, and the file holds only the line.
    try testing.expect(try install(testing.allocator, dir, "config", inc, &.{}));
    {
        const got = try readAll(file);
        defer testing.allocator.free(got);
        try testing.expectEqualStrings(inc_line ++ "\n", got);
        try testing.expectEqual(@as(u32, 0o700), (try sys.stat(dir)).mode & 0o777);
        try testing.expectEqual(@as(u32, 0o600), (try sys.stat(file)).mode & 0o777);
    }
    // Run twice: nothing changes.
    try testing.expect(!try install(testing.allocator, dir, "config", inc, &.{}));

    // An existing file keeps its bytes, CRLF and a last line with no newline included.
    const original = "# mine\nHost *\n  SendEnv LANG\r\n  User me\r\nHost b\n  Port 2";
    try writeFile(file, original, 0o644);
    try testing.expectEqual(State.absent, try state(testing.allocator, file, inc));
    try testing.expect(try install(testing.allocator, dir, "config", inc, &.{}));
    {
        const got = try readAll(file);
        defer testing.allocator.free(got);
        try testing.expectEqualStrings(inc_line ++ "\n" ++ original, got);
    }
    try testing.expectEqual(State.first, try state(testing.allocator, file, inc));
    // Uninstall gives the original back, byte for byte.
    try testing.expect(try uninstall(testing.allocator, dir, "config", inc));
    {
        const got = try readAll(file);
        defer testing.allocator.free(got);
        try testing.expectEqualStrings(original, got);
    }
    try testing.expect(!try uninstall(testing.allocator, dir, "config", inc));

    // A copy inside a `Host` block is moved to the front, and is the only one left.
    const inside = "Host x\n  " ++ inc_line ++ "\n  User y\n";
    try writeFile(file, inside, 0o600);
    try testing.expectEqual(State.misplaced, try state(testing.allocator, file, inc));
    try testing.expect(try install(testing.allocator, dir, "config", inc, &.{}));
    {
        const got = try readAll(file);
        defer testing.allocator.free(got);
        try testing.expectEqualStrings(inc_line ++ "\nHost x\n  User y\n", got);
    }
    // Nothing is left beside the file.
    const left = try sys.listDir(testing.allocator, dir);
    defer sys.freeNames(testing.allocator, left);
    // The settings, and the lock file that stays.
    try testing.expectEqual(@as(usize, 2), left.len);
}

test "a settings file that is a link, or not the user's to trust, is never rewritten" {
    var td = try testdir.make();
    defer td.remove();
    var dir_buf: sys.PathBuf = undefined;
    const dir = try sys.pathZ(&dir_buf, "{s}/.ssh", .{td.path()});
    try sys.mkdirPrivate(dir);
    var file_buf: sys.PathBuf = undefined;
    const file = try sys.pathZ(&file_buf, "{s}/config", .{dir});
    var real_buf: sys.PathBuf = undefined;
    const real = try sys.pathZ(&real_buf, "{s}/dotfiles-config", .{td.path()});
    try writeFile(real, "Host a\n", 0o600);
    try testing.expectEqual(@as(c_int, 0), std.c.symlink(real.ptr, file.ptr));
    try testing.expectError(error.NotRegular, install(testing.allocator, dir, "config", inc, &.{}));
    try testing.expectError(error.NotRegular, uninstall(testing.allocator, dir, "config", inc));
    try testing.expectEqual(State.absent, try state(testing.allocator, file, inc));
    // The target is untouched, and the link is still a link.
    const got = try readAll(real);
    defer testing.allocator.free(got);
    try testing.expectEqualStrings("Host a\n", got);
    try testing.expectEqual(sys.Info.Kind.symlink, (try sys.stat(file)).kind);
    try sys.unlink(file);

    // Writable by the group or by others.
    try writeFile(file, "Host a\n", 0o666);
    try testing.expectError(error.WritableByOthers, install(testing.allocator, dir, "config", inc, &.{}));
    try sys.chmod(file, 0o620);
    try testing.expectError(error.WritableByOthers, install(testing.allocator, dir, "config", inc, &.{}));
    try sys.chmod(file, 0o644);
    try testing.expect(try install(testing.allocator, dir, "config", inc, &.{}));

    // A directory where the file should be.
    try sys.unlink(file);
    try sys.mkdirPrivate(file);
    try testing.expectError(error.NotRegular, install(testing.allocator, dir, "config", inc, &.{}));
    try sys.rmdir(file);
    try sys.unlink(real);
}

test "a hostile include path or file name is refused before anything is read" {
    var td = try testdir.make();
    defer td.remove();
    for ([_][]const u8{ "relative", "/a\nHost *", "/a\"b", "/a%db", "/x/../y" }) |p| {
        try testing.expectError(error.BadPath, install(testing.allocator, td.path(), "config", p, &.{}));
    }
    try testing.expectError(error.BadPath, install(testing.allocator, td.path(), "../config", inc, &.{}));
    const left = try sys.listDir(testing.allocator, td.path());
    defer sys.freeNames(testing.allocator, left);
    try testing.expectEqual(@as(usize, 0), left.len);
}

test "a settings file too large is refused" {
    var td = try testdir.make();
    defer td.remove();
    var file_buf: sys.PathBuf = undefined;
    const file = try sys.pathZ(&file_buf, "{s}/config", .{td.path()});
    const big = try testing.allocator.alloc(u8, config_max + 1);
    defer testing.allocator.free(big);
    @memset(big, '#');
    try writeFile(file, big, 0o600);
    try testing.expectError(error.TooLarge, install(testing.allocator, td.path(), "config", inc, &.{}));
    try sys.unlink(file);
}

test "a Host line of the user's settings that names a computer is a collision" {
    const alias = [_][]const u8{ "prod", "try-bun", "main" };
    const text =
        \\# Host prod
        \\Host github.com
        \\  User git
        \\Host *
        \\  ServerAliveInterval 30
        \\Host staging db
        \\  User x
        \\
    ;
    // The names that are no computer's, and the one everything matches, are no collision.
    try testing.expectEqual(@as(?usize, null), findCollision(text, &alias));
    try testing.expectEqual(@as(?usize, null), findCollision("", &alias));
    const hits = [_]struct { text: []const u8, at: usize }{
        .{ .text = "Host prod\n  User x\n", .at = 0 },
        .{ .text = "Host PROD\n", .at = 0 },
        .{ .text = "host prod\n", .at = 0 },
        .{ .text = "Host=prod\n", .at = 0 },
        .{ .text = "Host \"prod\"\n", .at = 0 },
        .{ .text = "  Host a prod b\n", .at = 0 },
        .{ .text = "Host\tprod\n", .at = 0 },
        .{ .text = "Host a\nHost try-bun\n", .at = 1 },
        .{ .text = "Host pr*\n", .at = 0 },
        .{ .text = "Host p?od\n", .at = 0 },
        .{ .text = "Host *od\n", .at = 0 },
        .{ .text = "Host try-*\n", .at = 1 },
        .{ .text = "Match host prod\n", .at = 0 },
        .{ .text = "Match originalhost a,try-bun\n", .at = 1 },
        .{ .text = "Match host=main\n", .at = 2 },
        .{ .text = "Host * !prod\nHost m*n\n", .at = 2 },
    };
    for (hits) |h| {
        try testing.expectEqual(@as(?usize, h.at), findCollision(h.text, &alias));
    }
    // A negated pattern does not name a host, and a name alone is not a collision when the
    // pattern that holds it is only the everything-pattern.
    try testing.expectEqual(@as(?usize, null), findCollision("Host * !prod\n", &alias));
    try testing.expectEqual(@as(?usize, null), findCollision("Host prods\n", &alias));
    try testing.expectEqual(@as(?usize, null), findCollision("Match user prod\n", &alias));
    try testing.expectEqual(@as(?usize, null), findCollision("Match all\n", &alias));
}

test "the include is not installed over a Host line that is a computer's name" {
    var td = try testdir.make();
    defer td.remove();
    var dir_buf: sys.PathBuf = undefined;
    const dir = try sys.pathZ(&dir_buf, "{s}/.ssh", .{td.path()});
    try sys.mkdirPrivate(dir);
    var file_buf: sys.PathBuf = undefined;
    const file = try sys.pathZ(&file_buf, "{s}/config", .{dir});
    const mine = "Host prod\n  HostName prod.example.com\n  User deploy\n";
    try writeFile(file, mine, 0o600);
    for ([_][]const u8{ "prod", "main" }) |name| {
        const names_given = [_][]const u8{ "main", "other", name };
        const result = install(testing.allocator, dir, "config", inc, names_given[0..]);
        if (std.mem.eql(u8, name, "prod")) {
            try testing.expectError(error.AliasCollision, result);
            // Nothing was written.
            const got = try readAll(file);
            defer testing.allocator.free(got);
            try testing.expectEqualStrings(mine, got);
        } else {
            try testing.expect(try result);
        }
    }
    try testing.expectError(error.AliasCollision, checkAliases(testing.allocator, file, &.{"prod"}));
    try checkAliases(testing.allocator, file, &.{ "main", "try-bun" });
    // No settings file: nothing to collide with.
    try sys.unlink(file);
    try checkAliases(testing.allocator, file, &.{"prod"});
}

test "the rewrite keeps the permissions of the file, and a run that finds the lock taken stops" {
    var td = try testdir.make();
    defer td.remove();
    var dir_buf: sys.PathBuf = undefined;
    const dir = try sys.pathZ(&dir_buf, "{s}/.ssh", .{td.path()});
    try sys.mkdirPrivate(dir);
    var file_buf: sys.PathBuf = undefined;
    const file = try sys.pathZ(&file_buf, "{s}/config", .{dir});
    for ([_]u32{ 0o600, 0o644, 0o640, 0o400 }) |mode| {
        try writeFile(file, "Host a\n", 0o600);
        try sys.chmod(file, @intCast(mode));
        try testing.expect(try install(testing.allocator, dir, "config", inc, &.{}));
        try testing.expectEqual(mode, (try sys.stat(file)).mode & 0o777);
        try testing.expect(try uninstall(testing.allocator, dir, "config", inc));
        try testing.expectEqual(mode, (try sys.stat(file)).mode & 0o777);
    }
    // A mode that others can write is never kept: the file is refused (`WritableByOthers`).
    try sys.chmod(file, 0o600);
    try writeFile(file, "Host a\n", 0o600);
    try sys.chmod(file, 0o664);
    try testing.expectError(error.WritableByOthers, install(testing.allocator, dir, "config", inc, &.{}));

    // Another run holds the lock: this one never writes, and never waits.
    try sys.chmod(file, 0o600);
    var lock_buf: sys.PathBuf = undefined;
    const lock_path = try sys.pathZ(&lock_buf, "{s}/{s}", .{ dir, lock_name });
    const held = try sys.open(lock_path, .read_write_create);
    try sys.lockExclusive(held);
    try testing.expectError(error.Busy, install(testing.allocator, dir, "config", inc, &.{}));
    try testing.expectError(error.Busy, uninstall(testing.allocator, dir, "config", inc));
    {
        const got = try readAll(file);
        defer testing.allocator.free(got);
        try testing.expectEqualStrings("Host a\n", got);
    }
    sys.close(held);
    try testing.expect(try install(testing.allocator, dir, "config", inc, &.{}));
}

test "the settings are read through the descriptor that was checked" {
    var td = try testdir.make();
    defer td.remove();
    var dir_buf: sys.PathBuf = undefined;
    const dir = try sys.pathZ(&dir_buf, "{s}/.ssh", .{td.path()});
    try sys.mkdirPrivate(dir);
    var file_buf: sys.PathBuf = undefined;
    const file = try sys.pathZ(&file_buf, "{s}/config", .{dir});
    // A dotfiles manager makes the settings a link to a file of its own. Looking at the settings
    // follows it, to a file that is the user's or root's and no one else can write.
    var target_buf: sys.PathBuf = undefined;
    const target = try sys.pathZ(&target_buf, "{s}/target", .{td.path()});
    try writeFile(target, inc_line ++ "\nHost prod\n", 0o600);
    try testing.expectEqual(@as(c_int, 0), std.c.symlink(target.ptr, file.ptr));
    try testing.expectEqual(State.first, try state(testing.allocator, file, inc));
    try testing.expectError(error.AliasCollision, checkAliases(testing.allocator, file, &.{ "main", "prod" }));
    try checkAliases(testing.allocator, file, &.{ "main", "try-bun" });
    // Rewriting never goes through a link: the rename would replace it.
    try testing.expectError(error.NotRegular, install(testing.allocator, dir, "config", inc, &.{}));
    try testing.expectError(error.NotRegular, uninstall(testing.allocator, dir, "config", inc));
    try sys.chmod(target, 0o666);
    try testing.expectError(error.WritableByOthers, state(testing.allocator, file, inc));
    try testing.expectError(error.WritableByOthers, checkAliases(testing.allocator, file, &.{"main"}));
    try sys.chmod(target, 0o600);
    // The link and its target are untouched.
    {
        const got = try readAll(target);
        defer testing.allocator.free(got);
        try testing.expectEqualStrings(inc_line ++ "\nHost prod\n", got);
        try testing.expectEqual(sys.Info.Kind.symlink, (try sys.stat(file)).kind);
    }
    // A link to nothing holds no settings to look at, and none to rewrite.
    try sys.unlink(file);
    var nowhere_buf: sys.PathBuf = undefined;
    const nowhere = try sys.pathZ(&nowhere_buf, "{s}/nowhere", .{td.path()});
    try testing.expectEqual(@as(c_int, 0), std.c.symlink(nowhere.ptr, file.ptr));
    try testing.expectEqual(State.absent, try state(testing.allocator, file, inc));
    try checkAliases(testing.allocator, file, &.{"prod"});
    try testing.expectError(error.NotRegular, install(testing.allocator, dir, "config", inc, &.{}));
    try sys.unlink(file);
    try sys.unlink(target);
}

test "the lock file stays, so that every run locks the same file" {
    var td = try testdir.make();
    defer td.remove();
    var dir_buf: sys.PathBuf = undefined;
    const dir = try sys.pathZ(&dir_buf, "{s}/.ssh", .{td.path()});
    try sys.mkdirPrivate(dir);
    var lock_buf: sys.PathBuf = undefined;
    const lock_path = try sys.pathZ(&lock_buf, "{s}/{s}", .{ dir, lock_name });
    try testing.expect(try install(testing.allocator, dir, "config", inc, &.{}));
    const first = try sys.stat(lock_path);
    try testing.expect(try uninstall(testing.allocator, dir, "config", inc));
    try testing.expect(try install(testing.allocator, dir, "config", inc, &.{}));
    const second = try sys.stat(lock_path);
    // One file for every run: a run that waited on a deleted one would not be stopped by another.
    try testing.expect(first.sameFile(second));
    try testing.expectEqual(@as(u32, 0o600), second.mode & 0o777);
    // A run that holds the lock stops one that comes after a run that has finished.
    const held = try sys.open(lock_path, .read_write_create);
    defer sys.close(held);
    try sys.lockExclusive(held);
    try testing.expectError(error.Busy, uninstall(testing.allocator, dir, "config", inc));
    try testing.expectError(error.Busy, install(testing.allocator, dir, "config", inc, &.{}));
}

const inc_remote = "/Users/me/Library/Application Support/Ravine/ssh/remote.conf";
const inc_remote_line = "Include \"" ++ inc_remote ++ "\"";

test "two include lines are put first in their order, added to one already there, and taken out together" {
    var td = try testdir.make();
    defer td.remove();
    var dir_buf: sys.PathBuf = undefined;
    const dir = try sys.pathZ(&dir_buf, "{s}/.ssh", .{td.path()});
    var file_buf: sys.PathBuf = undefined;
    const file = try sys.pathZ(&file_buf, "{s}/config", .{dir});
    const both = [_][]const u8{ inc, inc_remote };
    const top = inc_line ++ "\n" ++ inc_remote_line ++ "\n";

    try testing.expect(try installAll(testing.allocator, dir, "config", &both, &.{}));
    {
        const got = try readAll(file);
        defer testing.allocator.free(got);
        try testing.expectEqualStrings(top, got);
    }
    // Run twice: nothing changes, and the first is still found first.
    try testing.expect(!try installAll(testing.allocator, dir, "config", &both, &.{}));
    try testing.expectEqual(State.first, try state(testing.allocator, file, inc));
    try testing.expectEqual(State.misplaced, try state(testing.allocator, file, inc_remote));

    // Settings that hold only the first line, as an older install left them, gain the second
    // after it; a comment or a blank line between the two is no setting.
    const mine = "Host *\n  User me\n";
    for ([_][]const u8{
        inc_line ++ "\n" ++ mine,
        mine ++ inc_remote_line ++ "\n",
        inc_remote_line ++ "\n" ++ inc_line ++ "\n" ++ mine,
        "Host x\n  " ++ inc_line ++ "\n" ++ inc_remote_line ++ "\nHost *\n  User me\n",
    }) |before| {
        try writeFile(file, before, 0o600);
        try testing.expect(try installAll(testing.allocator, dir, "config", &both, &.{}));
        const got = try readAll(file);
        defer testing.allocator.free(got);
        try testing.expect(std.mem.startsWith(u8, got, top));
        try testing.expectEqual(@as(usize, 1), std.mem.count(u8, got, inc_line));
        try testing.expectEqual(@as(usize, 1), std.mem.count(u8, got, inc_remote_line));
        try testing.expect(std.mem.endsWith(u8, got, "Host *\n  User me\n"));
    }
    try writeFile(file, "# ravine\n" ++ inc_line ++ "\n\n# remote\n" ++ inc_remote_line ++ "\n" ++ mine, 0o600);
    try testing.expect(!try installAll(testing.allocator, dir, "config", &both, &.{}));

    // Taken out together, and nothing else with them; one alone leaves the other.
    try writeFile(file, top ++ mine, 0o600);
    try testing.expect(try uninstall(testing.allocator, dir, "config", inc_remote));
    {
        const got = try readAll(file);
        defer testing.allocator.free(got);
        try testing.expectEqualStrings(inc_line ++ "\n" ++ mine, got);
    }
    try testing.expect(try uninstallAll(testing.allocator, dir, "config", &both));
    {
        const got = try readAll(file);
        defer testing.allocator.free(got);
        try testing.expectEqualStrings(mine, got);
    }
    try testing.expect(!try uninstallAll(testing.allocator, dir, "config", &both));
    // No line, a line said twice, or more than are installed at once: nothing is read.
    try testing.expectError(error.BadPath, installAll(testing.allocator, dir, "config", &.{}, &.{}));
    try testing.expectError(error.BadPath, installAll(testing.allocator, dir, "config", &.{ inc, inc }, &.{}));
    try testing.expectError(error.BadPath, uninstallAll(testing.allocator, dir, "config", &@as([includes_max + 1][]const u8, @splat(inc))));
}

test "ensureRavineConf creates config, remote.conf and ravine.conf without clobbering existing entries" {
    var td = try testdir.make();
    defer td.remove();
    var data_buf: sys.PathBuf = undefined;
    const data = try sys.pathZ(&data_buf, "{s}/Application Support/Ravine", .{td.path()});
    var parent_buf: sys.PathBuf = undefined;
    try sys.mkdirPrivate(try sys.pathZ(&parent_buf, "{s}/Application Support", .{td.path()}));

    try ensureRavineConf(testing.allocator, data);

    var local_buf: sys.PathBuf = undefined;
    const local_path = try sys.pathZ(&local_buf, "{s}/ssh/config", .{data});
    var remote_buf: sys.PathBuf = undefined;
    const remote_path = try sys.pathZ(&remote_buf, "{s}/ssh/remote.conf", .{data});
    var ravine_buf: sys.PathBuf = undefined;
    const ravine_path = try sys.pathZ(&ravine_buf, "{s}/ssh/ravine.conf", .{data});

    const local_text = try readAll(local_path);
    defer testing.allocator.free(local_text);
    try testing.expectEqualStrings(managed_header, local_text);
    const remote_text = try readAll(remote_path);
    defer testing.allocator.free(remote_text);
    try testing.expectEqualStrings(managed_header, remote_text);

    const ravine_text = try readAll(ravine_path);
    defer testing.allocator.free(ravine_text);
    const want_ravine = try std.fmt.allocPrint(
        testing.allocator,
        ravine_conf_header ++ "Include \"{s}\"\nInclude \"{s}\"\n",
        .{ local_path, remote_path },
    );
    defer testing.allocator.free(want_ravine);
    try testing.expectEqualStrings(want_ravine, ravine_text);

    // Existing local and remote entries are preserved across subsequent ensureRavineConf calls.
    try writeFile(local_path, "Host main\n  User ravine\n", 0o600);
    try writeFile(remote_path, "Host api.devbox\n  User ravine\n", 0o600);
    try ensureRavineConf(testing.allocator, data);
    const local_after = try readAll(local_path);
    defer testing.allocator.free(local_after);
    try testing.expectEqualStrings("Host main\n  User ravine\n", local_after);
    const remote_after = try readAll(remote_path);
    defer testing.allocator.free(remote_after);
    try testing.expectEqualStrings("Host api.devbox\n  User ravine\n", remote_after);

    // Hostile data_dir is refused before creating anything.
    try testing.expectError(error.BadPath, ensureRavineConf(testing.allocator, "relative/data"));
}

test "installRavine installs one ravine.conf line, migrates legacy two-line configs, and uninstallRavine removes all" {
    var td = try testdir.make();
    defer td.remove();
    var data_buf: sys.PathBuf = undefined;
    const data = try sys.pathZ(&data_buf, "{s}/data", .{td.path()});
    var ssh_dir_buf: sys.PathBuf = undefined;
    const ssh_dir = try sys.pathZ(&ssh_dir_buf, "{s}/.ssh", .{td.path()});
    var cfg_buf: sys.PathBuf = undefined;
    const cfg = try sys.pathZ(&cfg_buf, "{s}/config", .{ssh_dir});

    // Absent before install.
    {
        var st = try ravineState(testing.allocator, cfg, data);
        defer st.deinit(testing.allocator);
        try testing.expectEqual(State.absent, st.state);
        try testing.expectEqual(State.absent, st.local);
        try testing.expectEqual(State.absent, st.remote);
        try testing.expect(!st.is_symlink);
    }

    // Fresh install adds ONE include line and creates ravine.conf.
    try testing.expect(try installRavine(testing.allocator, cfg, data));
    try testing.expect(!try installRavine(testing.allocator, cfg, data));
    {
        var st = try ravineState(testing.allocator, cfg, data);
        defer st.deinit(testing.allocator);
        try testing.expectEqual(State.first, st.state);
        try testing.expectEqual(State.first, st.local);
        try testing.expectEqual(State.first, st.remote);
        try testing.expect(!st.is_symlink);
        const got = try readAll(cfg);
        defer testing.allocator.free(got);
        const want = try std.fmt.allocPrint(testing.allocator, "{s}\n", .{st.include_line});
        defer testing.allocator.free(want);
        try testing.expectEqualStrings(want, got);
    }

    // Legacy two-line install still reports `.first` in ravineState for backward compatibility,
    // and installRavine atomically replaces both legacy lines with the single ravine.conf line.
    const legacy_text = try std.fmt.allocPrint(
        testing.allocator,
        "Include \"{s}/ssh/config\"\nInclude \"{s}/ssh/remote.conf\"\nHost prod\n  User deploy\n",
        .{ data, data },
    );
    defer testing.allocator.free(legacy_text);
    try writeFile(cfg, legacy_text, 0o600);
    {
        var st = try ravineState(testing.allocator, cfg, data);
        defer st.deinit(testing.allocator);
        try testing.expectEqual(State.first, st.state);
        try testing.expectEqual(State.first, st.local);
        try testing.expectEqual(State.first, st.remote);
    }
    try testing.expect(try installRavine(testing.allocator, cfg, data));
    {
        const got = try readAll(cfg);
        defer testing.allocator.free(got);
        const want = try std.fmt.allocPrint(
            testing.allocator,
            "Include \"{s}/ssh/ravine.conf\"\nHost prod\n  User deploy\n",
            .{data},
        );
        defer testing.allocator.free(want);
        try testing.expectEqualStrings(want, got);
    }

    // uninstallRavine removes ravine.conf and any legacy lines, keeping user lines intact.
    try testing.expect(try uninstallRavine(testing.allocator, cfg, data));
    {
        const got = try readAll(cfg);
        defer testing.allocator.free(got);
        try testing.expectEqualStrings("Host prod\n  User deploy\n", got);
    }
    try testing.expect(!try uninstallRavine(testing.allocator, cfg, data));

    // Legacy two-line config is also cleaned up completely by uninstallRavine.
    try writeFile(cfg, legacy_text, 0o600);
    try testing.expect(try uninstallRavine(testing.allocator, cfg, data));
    {
        const got = try readAll(cfg);
        defer testing.allocator.free(got);
        try testing.expectEqualStrings("Host prod\n  User deploy\n", got);
    }
}

test "ravineState detects symlinked ~/.ssh/config and installRavine refuses rewrite without touching target" {
    var td = try testdir.make();
    defer td.remove();
    var data_buf: sys.PathBuf = undefined;
    const data = try sys.pathZ(&data_buf, "{s}/data", .{td.path()});
    var ssh_dir_buf: sys.PathBuf = undefined;
    const ssh_dir = try sys.pathZ(&ssh_dir_buf, "{s}/.ssh", .{td.path()});
    try sys.mkdirPrivate(ssh_dir);
    var cfg_buf: sys.PathBuf = undefined;
    const cfg = try sys.pathZ(&cfg_buf, "{s}/config", .{ssh_dir});
    var target_buf: sys.PathBuf = undefined;
    const target = try sys.pathZ(&target_buf, "{s}/dotfiles-ssh-config", .{td.path()});

    try writeFile(target, "Host prod\n  User ops\n", 0o600);
    try testing.expectEqual(@as(c_int, 0), std.c.symlink(target.ptr, cfg.ptr));

    {
        var st = try ravineState(testing.allocator, cfg, data);
        defer st.deinit(testing.allocator);
        try testing.expect(st.is_symlink);
        try testing.expectEqual(State.absent, st.state);
        try testing.expect(std.mem.startsWith(u8, st.include_line, "Include \""));
        try testing.expect(std.mem.endsWith(u8, st.ravine_conf_path, "/ssh/ravine.conf"));
    }

    // Refuses to rewrite symlink, leaves symlink and target completely untouched.
    try testing.expectError(error.NotRegular, installRavine(testing.allocator, cfg, data));
    try testing.expectError(error.NotRegular, uninstallRavine(testing.allocator, cfg, data));
    try testing.expectEqual(sys.Info.Kind.symlink, (try sys.stat(cfg)).kind);
    {
        const got = try readAll(target);
        defer testing.allocator.free(got);
        try testing.expectEqualStrings("Host prod\n  User ops\n", got);
    }

    // Once user pastes the single include line into their dotfiles target, ravineState sees `.first` with `is_symlink = true`.
    {
        var st = try ravineState(testing.allocator, cfg, data);
        defer st.deinit(testing.allocator);
        const updated = try std.fmt.allocPrint(testing.allocator, "{s}\nHost prod\n  User ops\n", .{st.include_line});
        defer testing.allocator.free(updated);
        try writeFile(target, updated, 0o600);
    }
    {
        var st = try ravineState(testing.allocator, cfg, data);
        defer st.deinit(testing.allocator);
        try testing.expect(st.is_symlink);
        try testing.expectEqual(State.first, st.state);
        try testing.expectEqual(State.first, st.local);
        try testing.expectEqual(State.first, st.remote);
    }
}

test "installRavine refuses with AliasCollision when user config collides with managed local or remote computer alias" {
    var td = try testdir.make();
    defer td.remove();
    var data_buf: sys.PathBuf = undefined;
    const data = try sys.pathZ(&data_buf, "{s}/data", .{td.path()});
    var ssh_dir_buf: sys.PathBuf = undefined;
    const ssh_dir = try sys.pathZ(&ssh_dir_buf, "{s}/.ssh", .{td.path()});
    try sys.mkdirPrivate(ssh_dir);
    var cfg_buf: sys.PathBuf = undefined;
    const cfg = try sys.pathZ(&cfg_buf, "{s}/config", .{ssh_dir});

    try ensureRavineConf(testing.allocator, data);
    var local_buf: sys.PathBuf = undefined;
    const local_path = try sys.pathZ(&local_buf, "{s}/ssh/{s}", .{ data, local_conf_name });
    var remote_buf: sys.PathBuf = undefined;
    const remote_path = try sys.pathZ(&remote_buf, "{s}/ssh/{s}", .{ data, remote_conf_name });

    // 1. Collision against local computer alias in `{data}/ssh/config`.
    try writeFile(local_path, managed_header ++ "\nHost main\n  User ravine\n", 0o600);
    const user_local_conflict = "Host main\n  HostName 10.0.0.10\n";
    try writeFile(cfg, user_local_conflict, 0o600);
    try testing.expectError(error.AliasCollision, installRavine(testing.allocator, cfg, data));
    {
        const after = try readAll(cfg);
        defer testing.allocator.free(after);
        try testing.expectEqualStrings(user_local_conflict, after);
    }

    // 2. Collision against remote computer alias in `{data}/ssh/remote.conf`.
    try writeFile(local_path, managed_header, 0o600);
    try writeFile(remote_path, managed_header ++ "\nHost api.devbox\n  User ravine\n", 0o600);
    const user_remote_conflict = "Host api.devbox\n  HostName 10.0.0.20\n";
    try writeFile(cfg, user_remote_conflict, 0o600);
    try testing.expectError(error.AliasCollision, installRavine(testing.allocator, cfg, data));
    {
        const after = try readAll(cfg);
        defer testing.allocator.free(after);
        try testing.expectEqualStrings(user_remote_conflict, after);
    }

    // 3. Contrast: non-colliding user Host block succeeds and preserves user config.
    const user_ok = "Host prod\n  HostName 10.0.0.30\n";
    try writeFile(cfg, user_ok, 0o600);
    try testing.expect(try installRavine(testing.allocator, cfg, data));
    {
        const after = try readAll(cfg);
        defer testing.allocator.free(after);
        try testing.expect(std.mem.endsWith(u8, after, user_ok));
    }
}
