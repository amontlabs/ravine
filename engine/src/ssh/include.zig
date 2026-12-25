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
/// The entries of this machine's computers whose name a `Host` line of the user's settings takes.
/// `ravine.conf` does not include it: it is read only by an ssh told so (`ssh -F`).
pub const aside_conf_name = "aside.conf";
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

/// The most include lines put in or taken out at once.
pub const includes_max = 6;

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

/// Reads the settings `config` to look at them, through the descriptor it opened, so that what was
/// checked is what was read: a regular file, the user's or root's, and no one else's to write. A
/// link, which a dotfiles manager makes of them, is followed to the file it names; that file may be
/// root's, as in a store no one writes. Null when it is not there.
fn readConfig(gpa: std.mem.Allocator, config: [:0]const u8) Error!?Loaded {
    var resolved_buf: [sys.path_max]u8 = undefined;
    const resolved = sys.realpath(config, &resolved_buf) catch |err| switch (err) {
        error.NotFound => return null,
        error.AccessDenied, error.OpenFailed, error.AlreadyExists => return error.ReadFailed,
        error.NameTooLong => return error.NameTooLong,
    };
    var path_buf: sys.PathBuf = undefined;
    const path = sys.pathZ(&path_buf, "{s}", .{resolved}) catch return error.NameTooLong;
    return loadedOf(sys.readTrustedFile(gpa, path, .{ .allow_root = true, .max_bytes = config_max }));
}

fn loadedOf(read: sys.TrustedReadError!?sys.TrustedFile) Error!?Loaded {
    const loaded = (read catch |err| return switch (err) {
        error.NotRegular => error.NotRegular,
        error.NotYours => error.NotYours,
        error.ModeForbidden => error.WritableByOthers,
        error.TooLarge => error.TooLarge,
        error.NameTooLong => error.NameTooLong,
        error.ReadFailed => error.ReadFailed,
        error.OutOfMemory => error.OutOfMemory,
    }) orelse return null;
    return .{ .text = loaded.bytes, .mode = loaded.info.mode & 0o777 };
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

/// Of two answers for one line, asked under two names of its file, the one that applies more.
pub fn betterState(a: State, b: State) State {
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

/// The files of a data directory that the user's settings include, and the line that includes
/// each: `ravine.conf`, which includes the other two, and those two, which an older Ravine
/// included by a line of their own.
const Managed = struct {
    ravine: File = .{},
    local: File = .{},
    remote: File = .{},

    const File = struct {
        path_buf: sys.PathBuf = undefined,
        path: [:0]const u8 = "",
        line_buf: [line_max]u8 = undefined,
        line: []const u8 = "",
    };

    /// Fills `self`, which stays where it is: its texts point into it.
    fn of(self: *Managed, data_dir: []const u8) error{ BadPath, NameTooLong }!void {
        const names_of = .{ .ravine = ravine_conf_name, .local = local_conf_name, .remote = remote_conf_name };
        inline for (.{ "ravine", "local", "remote" }) |field| {
            const file = &@field(self, field);
            file.path = try sys.pathZ(&file.path_buf, "{s}/ssh/{s}", .{ std.mem.trimEnd(u8, data_dir, "/"), @field(names_of, field) });
            file.line = try lineOf(&file.line_buf, file.path);
        }
    }

    fn lines(self: *const Managed) [3][]const u8 {
        return .{ self.ravine.line, self.local.line, self.remote.line };
    }
};

/// Ensures `{data_dir}/ssh/config` and `{data_dir}/ssh/remote.conf` exist (with the managed header
/// when missing) and atomically writes `{data_dir}/ssh/ravine.conf` including both.
pub fn ensureRavineConf(gpa: std.mem.Allocator, data_dir: []const u8) EnsureError!void {
    var managed: Managed = .{};
    try managed.of(data_dir);
    var dir_buf: sys.PathBuf = undefined;
    try sys.mkdirPrivate(try sys.pathZ(&dir_buf, "{s}", .{std.mem.trimEnd(u8, data_dir, "/")}));
    const ssh_dir = try sys.pathZ(&dir_buf, "{s}/ssh", .{std.mem.trimEnd(u8, data_dir, "/")});
    try sys.mkdirPrivate(ssh_dir);
    for ([_][]const u8{ local_conf_name, remote_conf_name }) |name| {
        switch (try sys.writeFileNew(ssh_dir, name, managed_header)) {
            .written, .kept => {},
        }
    }
    const body = try std.fmt.allocPrint(gpa, ravine_conf_header ++ "{s}\n{s}\n", .{ managed.local.line, managed.remote.line });
    defer gpa.free(body);
    try sys.writeFileAtomic(ssh_dir, ravine_conf_name, body);
}

/// Checks whether `user_ssh_config` is a symlink (`lstat`) and where Ravine's include stands:
/// single-line `Include "<data>/ssh/ravine.conf"` or legacy two-line `config` + `remote.conf`.
pub fn ravineState(gpa: std.mem.Allocator, user_ssh_config: [:0]const u8, data_dir: []const u8) Error!RavineState {
    var managed: Managed = .{};
    try managed.of(data_dir);
    const is_symlink = if (sys.stat(user_ssh_config)) |info| info.kind == .symlink else |err| switch (err) {
        error.NotFound => false,
        error.NameTooLong => return error.NameTooLong,
        error.AccessDenied, error.OpenFailed, error.AlreadyExists => return error.ReadFailed,
    };
    const include_line = try gpa.dupe(u8, managed.ravine.line);
    errdefer gpa.free(include_line);
    const ravine_conf_path = try gpa.dupe(u8, managed.ravine.path);
    errdefer gpa.free(ravine_conf_path);
    var res: RavineState = .{
        .state = .absent,
        .is_symlink = is_symlink,
        .include_line = include_line,
        .ravine_conf_path = ravine_conf_path,
        .local = .absent,
        .remote = .absent,
    };
    const loaded = (try readConfig(gpa, user_ssh_config)) orelse return res;
    defer gpa.free(loaded.text);

    const leading = managed.lines();
    const ravine = stateAmong(loaded.text, managed.ravine.line, &leading);
    const local = stateAmong(loaded.text, managed.local.line, &leading);
    const remote = stateAmong(loaded.text, managed.remote.line, &leading);
    // `ravine.conf` includes the other two: they stand at least where it does.
    res.local = betterState(local, ravine);
    res.remote = betterState(remote, ravine);
    res.state = if (res.local == .first and res.remote == .first)
        .first
    else if (ravine == .misplaced or local == .misplaced or remote == .misplaced)
        .misplaced
    else
        .absent;
    return res;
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

/// The words of a settings line as ssh reads them, up to its comment: a `#` where a word would start.
/// The quotes of either kind around a word, or around a part of it, are taken off, and so is a
/// backslash before a quote or another backslash, or before a space outside quotes; any other stays.
const LineWords = struct {
    rest: []const u8,
    /// Holds a word that something was taken off, until the next one is read. A longer one is cut.
    buf: *Buf,

    const Buf = [64 * 1024]u8;

    /// The words after the keyword of the line `raw` when that is `keyword`, else null.
    fn after(keyword: []const u8, raw: []const u8, buf: *Buf) ?LineWords {
        var line: LineWords = .{ .rest = std.mem.trim(u8, raw, " \t\r\x0c"), .buf = buf };
        if (!std.ascii.eqlIgnoreCase(line.word(" \t=") orelse return null, keyword)) return null;
        // One `=` may stand between the two.
        line.rest = std.mem.trimStart(u8, line.rest, " \t");
        if (std.mem.startsWith(u8, line.rest, "=")) line.rest = line.rest[1..];
        return line;
    }

    fn next(self: *LineWords) ?[]const u8 {
        return self.word(" \t");
    }

    /// The next word, up to any of `ends` outside quotes.
    fn word(self: *LineWords, ends: []const u8) ?[]const u8 {
        const rest = std.mem.trimStart(u8, self.rest, " \t");
        if (rest.len == 0 or rest[0] == '#') return null;
        var quote: ?u8 = null;
        var len: usize = 0;
        var i: usize = 0;
        while (i < rest.len) : (i += 1) {
            if (quote != null and rest[i] == quote.?) {
                quote = null;
                continue;
            }
            if (quote == null and std.mem.indexOfScalar(u8, ends, rest[i]) != null) break;
            if (quote == null and (rest[i] == '"' or rest[i] == '\'')) {
                quote = rest[i];
                continue;
            }
            if (rest[i] == '\\' and i + 1 < rest.len) switch (rest[i + 1]) {
                '"', '\'', '\\' => i += 1,
                ' ' => i += @intFromBool(quote == null),
                else => {},
            };
            if (len < self.buf.len) self.buf[len] = rest[i];
            len += 1;
        }
        self.rest = rest[i..];
        return if (len == i) rest[0..i] else self.buf[0..@min(len, self.buf.len)];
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

/// Earliest index in `aliases` that the pattern list `patterns` takes the place of, or null: one
/// a pattern of it matches, and no negated pattern, which leaves the name out whatever else does.
/// `patterns` is read anew for each look at it.
fn listTakesPlaceOfAny(patterns: anytype, aliases: []const []const u8) ?usize {
    var from: usize = 0;
    while (true) {
        var best: ?usize = null;
        var it = patterns;
        while (it.next()) |item| {
            for (aliases[from .. best orelse aliases.len], from..) |name, i| if (takesPlaceOf(item, name)) {
                best = i;
                break;
            };
        }
        const found = best orelse return null;
        it = patterns;
        while (it.next()) |item| {
            if (item.len > 1 and item[0] == '!' and globMatch(item[1..], aliases[found])) break;
        } else return found;
        from = found + 1;
    }
}

/// Earliest index in `aliases` that the single settings line `raw` takes the place of, or null. Its
/// words are read with `buf`.
fn lineTakesPlaceOfAny(raw: []const u8, aliases: []const []const u8, buf: *LineWords.Buf) ?usize {
    if (LineWords.after("host", raw, buf)) |patterns| return listTakesPlaceOfAny(patterns, aliases);
    var words = LineWords.after("match", raw, buf) orelse return null;
    var best: ?usize = null;
    while (words.next()) |word| {
        if (!criterionTakesArgument(word)) continue;
        const end = std.mem.indexOfScalar(u8, word, '=') orelse word.len;
        const is_host = std.ascii.eqlIgnoreCase(word[0..end], "host") or std.ascii.eqlIgnoreCase(word[0..end], "originalhost");
        // Its argument follows a `=`, or is the next word, before which an older ssh takes a `=` too.
        var argument = word[@min(end + 1, word.len)..];
        if (argument.len == 0) {
            words.rest = std.mem.trimStart(u8, words.rest, " \t=");
            argument = words.next() orelse return best;
        }
        if (!is_host) continue;
        if (listTakesPlaceOfAny(std.mem.splitScalar(u8, argument, ','), aliases[0 .. best orelse aliases.len])) |idx| best = idx;
    }
    return best;
}

/// The place in `aliases` of the first name that a `Host` or `Match host` line of the settings
/// `text` takes the place of. A computer with that name would answer `ssh <name>` in place of the
/// host the user has set up under it. A file the settings include is `Reserved`'s to read.
pub fn findCollision(text: []const u8, aliases: []const []const u8) ?usize {
    if (aliases.len == 0) return null;
    var best: ?usize = null;
    var buf: LineWords.Buf = undefined;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const limit = best orelse aliases.len;
        if (lineTakesPlaceOfAny(raw, aliases[0..limit], &buf)) |idx| {
            best = idx;
            if (idx == 0) return 0;
        }
    }
    return best;
}

/// Refuses when a line of the settings file `config`, or of a file it includes, takes the place of
/// one of `aliases`. A file that is not there takes no place.
pub fn checkAliases(gpa: std.mem.Allocator, config: [:0]const u8, aliases: []const []const u8) Error!void {
    const loaded = (try readConfig(gpa, config)) orelse return;
    defer gpa.free(loaded.text);
    return refuseCollision(gpa, std.fs.path.dirname(config) orelse ".", loaded.text, aliases);
}

/// `checkAliases` of `here`, the computers of this machine. Of `on_servers`, those of servers, only a
/// line of the settings file itself takes the place: their entries are written all or none, so one
/// name in a file it includes would cost every computer of every server its entry. Ravine's come
/// before it, so `ssh <computer>.<server>` reaches the computer.
pub fn checkEntries(gpa: std.mem.Allocator, config: [:0]const u8, here: []const []const u8, on_servers: []const []const u8) Error!void {
    const loaded = (try readConfig(gpa, config)) orelse return;
    defer gpa.free(loaded.text);
    try refuseOwnCollision(loaded.text, on_servers);
    return refuseCollision(gpa, std.fs.path.dirname(config) orelse ".", loaded.text, here);
}

/// Refuses when a line of `text` itself takes the place of one of `aliases`.
fn refuseOwnCollision(text: []const u8, aliases: []const []const u8) error{AliasCollision}!void {
    if (findCollision(text, aliases) != null) return error.AliasCollision;
}

/// `checkAliases`, of the settings `text`, read from a file of the directory `dir`.
fn refuseCollision(gpa: std.mem.Allocator, dir: []const u8, text: []const u8, aliases: []const []const u8) Error!void {
    const taken = try gpa.alloc(bool, aliases.len);
    defer gpa.free(taken);
    @memset(taken, false);
    try Reserved.read(gpa, dir, text, aliases, taken);
    if (std.mem.indexOfScalar(bool, taken, true) != null) return error.AliasCollision;
}

/// Which of `aliases` a line of the settings file `config`, or of a file it includes, takes the place
/// of, each at its own place in `collisions`, all from one read of the files.
pub fn aliasCollisions(gpa: std.mem.Allocator, config: [:0]const u8, aliases: []const []const u8, collisions: []bool) Error!void {
    std.debug.assert(aliases.len == collisions.len);
    @memset(collisions, false);
    if (aliases.len == 0) return;
    const loaded = (try readConfig(gpa, config)) orelse return;
    defer gpa.free(loaded.text);
    return Reserved.read(gpa, std.fs.path.dirname(config) orelse ".", loaded.text, aliases, collisions);
}

/// The names the user's settings take, looked for in a settings file and in each file it includes,
/// found as ssh finds them: relative to the directory of the settings, `~/.ssh`, with `~` and the
/// wildcards of a shell. A name in a file that is included only for some hosts is taken all the same.
/// The files are only searched for names, so one that others can write is read too: all it could do
/// is keep a computer from its name.
const Reserved = struct {
    /// Holds what is read until the end: the lines of a file are read while those it includes are.
    arena: std.mem.Allocator,
    dir: []const u8,
    home: []const u8,
    aliases: []const []const u8,
    taken: []bool,
    /// The files read, each once: two that include each other have an end.
    seen: std.ArrayList([]const u8) = .empty,
    buf: LineWords.Buf = undefined,

    fn read(gpa: std.mem.Allocator, dir: []const u8, text: []const u8, aliases: []const []const u8, taken: []bool) error{OutOfMemory}!void {
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const parent = std.fs.path.dirname(dir) orelse "/";
        var self: Reserved = .{
            .arena = arena_state.allocator(),
            .dir = dir,
            .home = if (std.mem.eql(u8, std.fs.path.basename(dir), ".ssh")) parent else sys.getenv("HOME") orelse parent,
            .aliases = aliases,
            .taken = taken,
        };
        try self.scan(text);
    }

    fn scan(self: *Reserved, text: []const u8) error{OutOfMemory}!void {
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |raw| {
            for (self.aliases, self.taken) |alias, *one| {
                if (!one.* and lineTakesPlaceOfAny(raw, &.{alias}, &self.buf) != null) one.* = true;
            }
            var words = LineWords.after("include", raw, &self.buf) orelse continue;
            // The files it names are read with the same buffer.
            while (words.next()) |pattern| try self.follow(try self.arena.dupe(u8, pattern));
        }
    }

    /// Reads each file the word `pattern` of an `Include` names.
    fn follow(self: *Reserved, pattern: []const u8) error{OutOfMemory}!void {
        if (pattern.len == 0) return;
        for ([_][]const u8{ "~/", "%d/", "${HOME}/" }) |home| {
            if (std.mem.startsWith(u8, pattern, home)) return self.walk(self.home, pattern[home.len..]);
        }
        return if (pattern[0] == '/') self.walk("", pattern[1..]) else self.walk(self.dir, pattern);
    }

    /// Reads each file under `base` that `rest`, the parts of a path left to match, names.
    fn walk(self: *Reserved, base: []const u8, rest: []const u8) error{OutOfMemory}!void {
        const slash = std.mem.indexOfScalar(u8, rest, '/') orelse return self.each(base, rest, null);
        const below = std.mem.trimStart(u8, rest[slash..], "/");
        return self.each(base, rest[0..slash], below);
    }

    /// Goes on with `below` in each entry of the directory `base` that `part` matches, or reads the
    /// entry when `part` is the last of the path.
    fn each(self: *Reserved, base: []const u8, part: []const u8, below: ?[]const u8) error{OutOfMemory}!void {
        if (std.mem.indexOfAny(u8, part, "*?[\\") == null) return self.enter(base, part, below);
        const pattern = try self.arena.dupeSentinel(u8, part, 0);
        const dir = try self.arena.dupeSentinel(u8, if (base.len == 0) "/" else base, 0);
        const found = sys.listDir(self.arena, dir) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.NotFound, error.AccessDenied, error.OpenFailed, error.NameTooLong, error.AlreadyExists => return,
        };
        for (found) |name| {
            if (fnmatch(pattern.ptr, (try self.arena.dupeSentinel(u8, name, 0)).ptr, fnm_period) == 0) try self.enter(base, name, below);
        }
    }

    fn enter(self: *Reserved, base: []const u8, name: []const u8, below: ?[]const u8) error{OutOfMemory}!void {
        const path = if (name.len == 0) base else try std.fmt.allocPrint(self.arena, "{s}/{s}", .{ base, name });
        return if (below) |rest| self.walk(path, rest) else self.open(path);
    }

    /// Reads the file at `path`, unless it was read, or is one of Ravine's own.
    fn open(self: *Reserved, path: []const u8) error{OutOfMemory}!void {
        var given_buf: sys.PathBuf = undefined;
        const given = sys.pathZ(&given_buf, "{s}", .{path}) catch return;
        var real_buf: [sys.path_max]u8 = undefined;
        const real = sys.realpath(given, &real_buf) catch return;
        if (isAny(real, self.seen.items)) return;
        const kept = try self.arena.dupeSentinel(u8, real, 0);
        try self.seen.append(self.arena, kept);
        const info = sys.stat(kept) catch return;
        if (info.kind != .file) return;
        const text = sys.readFileAlloc(self.arena, kept, config_max) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            // Nothing is known of what it names.
            error.NotFound, error.AccessDenied, error.OpenFailed, error.NameTooLong, error.AlreadyExists, error.TooLarge, error.ReadFailed => return,
        };
        // The names in the files of a Ravine are its computers'.
        for ([_][]const u8{ "# Managed by Ravine.", "# Written by Ravine." }) |start| if (std.mem.startsWith(u8, text, start)) return;
        try self.scan(text);
    }
};

/// `fnmatch(3)`, and `FNM_PERIOD`: a name that begins with a dot is matched only by one written out.
extern "c" fn fnmatch(pattern: [*:0]const u8, name: [*:0]const u8, flags: c_int) c_int;
const fnm_period: c_int = 4;

// ---------------------------------------------------------------------------------------------
// Writing the line
// ---------------------------------------------------------------------------------------------

const lock_name = ".ravine-config.lock";

/// Settings about to be rewritten: the directory they are in, opened once and locked, so that they
/// are read, replaced and flushed in one directory, whatever a link of its path comes to lead to.
/// The lock keeps two runs from rewriting them at once. A run that finds it taken stops: it never
/// waits, and never writes over the other's result. The lock's file stays where it is when a run
/// ends: one that was removed while held would let a run that opened it before, and one that makes
/// it again, each hold a lock.
const Rewrite = struct {
    dir: sys.Dir,
    lock: sys.FileLock,
    name_buf: sys.PathBuf = undefined,
    name: [:0]const u8,

    /// Fills `self`, which stays where it is until `end`; false when `ssh_dir` is not there.
    fn begin(self: *Rewrite, ssh_dir: [:0]const u8, name: []const u8) Error!bool {
        self.name = try sys.pathZ(&self.name_buf, "{s}", .{name});
        self.dir = sys.Dir.open(ssh_dir) catch |err| switch (err) {
            error.NotFound => return false,
            error.AccessDenied, error.OpenFailed, error.AlreadyExists => return error.ReadFailed,
            error.NameTooLong => return error.NameTooLong,
        };
        errdefer self.dir.deinit();
        self.lock = self.dir.lock(lock_name, false) catch |err| switch (err) {
            error.NameTooLong => return error.NameTooLong,
            error.AlreadyLocked => return error.Busy,
            error.LockFailed => return error.WriteFailed,
        };
        return true;
    }

    fn end(self: *Rewrite) void {
        self.lock.release();
        self.dir.deinit();
    }

    /// The settings as they are, null when there are none. They are the user's own, no one else's
    /// to write, and no link: the rename would replace the link, and not the file it leads to.
    fn read(self: *const Rewrite, gpa: std.mem.Allocator) Error!?Loaded {
        return loadedOf(self.dir.readTrusted(gpa, self.name, .{ .max_bytes = config_max }));
    }

    /// Puts `bytes` in their place, with the permissions those of `before` had.
    fn write(self: *const Rewrite, bytes: []const u8, before: ?Loaded) Error!void {
        try self.dir.replace(self.name, bytes, if (before) |b| b.mode & 0o644 else 0o600);
    }
};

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
    try sys.mkdirPrivate(ssh_dir);
    var rewrite: Rewrite = undefined;
    if (!try rewrite.begin(ssh_dir, config_name)) return error.WriteFailed;
    defer rewrite.end();
    const loaded = try rewrite.read(gpa);
    defer if (loaded) |l| gpa.free(l.text);
    const text: []const u8 = if (loaded) |l| l.text else "";
    try refuseCollision(gpa, ssh_dir, text, aliases);
    if (leads(text, lines)) return false;
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    withFirst(&out.writer, text, lines) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
    };
    try rewrite.write(out.written(), loaded);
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
    var rewrite: Rewrite = undefined;
    // Nothing to take the lines out of when there is no directory.
    if (!try rewrite.begin(ssh_dir, config_name)) return false;
    defer rewrite.end();
    const loaded = (try rewrite.read(gpa)) orelse return false;
    defer gpa.free(loaded.text);
    if (!holdsAny(loaded.text, lines)) return false;
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    copyWithout(&out.writer, loaded.text, lines) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
    };
    try rewrite.write(out.written(), loaded);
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
/// config file (`{data}/ssh/config` or `{data}/ssh/remote.conf`) to `out`: Ravine writes those lines
/// with no quotes and no comment. Slices point into `managed_text`, which must outlive `out`.
fn collectManagedAliases(gpa: std.mem.Allocator, out: *std.ArrayList([]const u8), managed_text: []const u8) error{OutOfMemory}!void {
    var lines = std.mem.splitScalar(u8, managed_text, '\n');
    while (lines.next()) |raw| {
        var words = std.mem.tokenizeAny(u8, raw, " \t\r");
        if (!std.ascii.eqlIgnoreCase(words.next() orelse continue, "host")) continue;
        while (words.next()) |item| {
            if (item[0] == '!' or std.mem.eql(u8, item, "*")) continue;
            try out.append(gpa, item);
        }
    }
}

/// Ensures `{data_dir}/ssh/ravine.conf` (plus `config` and `remote.conf`), installs ONE line
/// `Include "<data_dir>/ssh/ravine.conf"` at the top of `user_ssh_config`, and removes any
/// redundant legacy `config` / `remote.conf` include lines for the same `data_dir` in the same
/// atomic rewrite. Refuses symlinks with `error.NotRegular`, and refuses with
/// `error.AliasCollision` when a `Host` or `Match host` line in `user_ssh_config` collides with
/// a managed computer alias in `{data_dir}/ssh/config` or `{data_dir}/ssh/remote.conf`, as
/// `checkEntries` has it. Returns whether the file changed.
pub fn installRavine(gpa: std.mem.Allocator, user_ssh_config: [:0]const u8, data_dir: []const u8) Error!bool {
    var dir_buf: sys.PathBuf = undefined;
    const split = try splitConfigPath(&dir_buf, user_ssh_config);

    var managed: Managed = .{};
    try managed.of(data_dir);
    try ensureRavineConf(gpa, data_dir);

    try sys.mkdirPrivate(split.dir);
    var rewrite: Rewrite = undefined;
    if (!try rewrite.begin(split.dir, split.name)) return error.WriteFailed;
    defer rewrite.end();

    const loaded = try rewrite.read(gpa);
    defer if (loaded) |l| gpa.free(l.text);
    const text: []const u8 = if (loaded) |l| l.text else "";

    // Check managed computer aliases from `{data}/ssh/config` and `{data}/ssh/remote.conf`
    // against `user_ssh_config` before rewriting, so installing the include never shadows a
    // user's existing `Host` block.
    const local_loaded = try readConfig(gpa, managed.local.path);
    defer if (local_loaded) |l| gpa.free(l.text);
    const remote_loaded = try readConfig(gpa, managed.remote.path);
    defer if (remote_loaded) |l| gpa.free(l.text);
    var here: std.ArrayList([]const u8) = .empty;
    defer here.deinit(gpa);
    var on_servers: std.ArrayList([]const u8) = .empty;
    defer on_servers.deinit(gpa);
    if (local_loaded) |l| try collectManagedAliases(gpa, &here, l.text);
    if (remote_loaded) |l| try collectManagedAliases(gpa, &on_servers, l.text);
    try refuseOwnCollision(text, on_servers.items);
    try refuseCollision(gpa, split.dir, text, here.items);

    const ravine_line = managed.ravine.line;
    if (leads(text, &.{ravine_line}) and countExactLine(text, ravine_line) == 1 and !holdsAny(text, &.{ managed.local.line, managed.remote.line })) {
        return false;
    }

    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    out.writer.print("{s}\n", .{ravine_line}) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
    };
    copyWithout(&out.writer, text, &managed.lines()) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
    };
    try rewrite.write(out.written(), loaded);
    return true;
}

/// Removes `Include "<data_dir>/ssh/ravine.conf"` and any legacy `config` / `remote.conf` include
/// lines for `data_dir` from `user_ssh_config`: those that name `data_dir` as it is given, and, when it
/// is a link, those that name the directory it leads to. Refuses symlinks with `error.NotRegular`.
pub fn uninstallRavine(gpa: std.mem.Allocator, user_ssh_config: [:0]const u8, data_dir: []const u8) Error!bool {
    var dir_buf: sys.PathBuf = undefined;
    const split = try splitConfigPath(&dir_buf, user_ssh_config);

    var given_buf: sys.PathBuf = undefined;
    const given = try sys.pathZ(&given_buf, "{s}", .{std.mem.trimEnd(u8, data_dir, "/")});
    var real_buf: [sys.path_max]u8 = undefined;
    // One that does not resolve has the one name.
    const real = sys.realpath(given, &real_buf) catch given;
    var managed: [2]Managed = @splat(.{});
    var paths: [includes_max][]const u8 = undefined;
    var n: usize = 0;
    for (&managed, [_][]const u8{ given, real }, 0..) |*m, name, i| {
        if (i == 1 and std.mem.eql(u8, given, real)) break;
        m.of(name) catch |err| switch (err) {
            // No line was ever written of a name ssh does not take between quotes.
            error.BadPath => continue,
            error.NameTooLong => return error.NameTooLong,
        };
        for ([_][]const u8{ m.ravine.path, m.local.path, m.remote.path }) |path| {
            paths[n] = path;
            n += 1;
        }
    }
    if (n == 0) return error.BadPath;
    return uninstallAll(gpa, split.dir, split.name, paths[0..n]);
}

const testing = std.testing;

/// Where the include line of `include_path` stands in the settings file `config`.
fn state(gpa: std.mem.Allocator, config: [:0]const u8, include_path: []const u8) Error!State {
    var line_buf: [line_max]u8 = undefined;
    const line = try lineOf(&line_buf, include_path);
    const loaded = (try readConfig(gpa, config)) orelse return .absent;
    defer gpa.free(loaded.text);
    return stateIn(loaded.text, line);
}
const effective = @import("effective.zig");
const testdir = @import("io").testdir;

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

/// An allocator that makes the link at `link` lead to `to` at the first memory asked of it.
const Relink = struct {
    link: [:0]const u8,
    to: [:0]const u8,
    done: bool = false,

    fn allocator(self: *Relink) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }
    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *Relink = @ptrCast(@alignCast(ctx));
        if (!self.done) {
            self.done = true;
            _ = std.c.unlink(self.link.ptr);
            _ = std.c.symlink(self.to.ptr, self.link.ptr);
        }
        return testing.allocator.rawAlloc(len, alignment, ra);
    }
    fn resize(_: *anyopaque, m: []u8, a: std.mem.Alignment, n: usize, ra: usize) bool {
        return testing.allocator.rawResize(m, a, n, ra);
    }
    fn remap(_: *anyopaque, m: []u8, a: std.mem.Alignment, n: usize, ra: usize) ?[*]u8 {
        return testing.allocator.rawRemap(m, a, n, ra);
    }
    fn free(_: *anyopaque, m: []u8, a: std.mem.Alignment, ra: usize) void {
        testing.allocator.rawFree(m, a, ra);
    }
};

test "settings whose directory is a link are read and written in one directory, whatever the link becomes" {
    for ([_]bool{ true, false }) |installs| {
        var td = try testdir.make();
        defer td.remove();
        var a_buf: sys.PathBuf = undefined;
        const a = try sys.pathZ(&a_buf, "{s}/a", .{td.path()});
        var b_buf: sys.PathBuf = undefined;
        const b = try sys.pathZ(&b_buf, "{s}/b", .{td.path()});
        var link_buf: sys.PathBuf = undefined;
        const link = try sys.pathZ(&link_buf, "{s}/ssh", .{td.path()});
        for ([_][:0]const u8{ a, b }) |dir| try sys.mkdirPrivate(dir);
        const held = inc_line ++ "\nHost of-a\n";
        try testdir.writeFile(a, "config", if (installs) "Host of-a\n" else held);
        try testdir.writeFile(b, "config", "Host of-b\n");
        try testing.expectEqual(@as(c_int, 0), std.c.symlink(a.ptr, link.ptr));
        var relink: Relink = .{ .link = link, .to = b };
        const changed = if (installs)
            try install(relink.allocator(), link, "config", inc, &.{})
        else
            try uninstall(relink.allocator(), link, "config", inc);
        try testing.expect(changed and relink.done);
        var file_buf: sys.PathBuf = undefined;
        for ([_][:0]const u8{ a, b }, [_][]const u8{ if (installs) held else "Host of-a\n", "Host of-b\n" }) |dir, want| {
            const got = try readAll(try sys.pathZ(&file_buf, "{s}/config", .{dir}));
            defer testing.allocator.free(got);
            try testing.expectEqualStrings(want, got);
        }
    }
}

test "a Host line that leaves a name out with a negated pattern takes no place of it" {
    const names_of = [_][]const u8{ "api.devbox", "web.devbox" };
    for ([_]struct { []const u8, ?usize }{
        .{ "Host *.devbox !api.devbox\n", 1 },
        .{ "Host !api.devbox *.devbox\n", 1 },
        .{ "Host *.devbox !*.devbox\n", null },
        .{ "Match host *.devbox,!api.devbox\n", 1 },
        // What another line leaves out, this one names.
        .{ "Host *.devbox !api.devbox\nHost api.devbox\n", 0 },
        .{ "Host *.devbox !other.devbox\n", 0 },
    }) |case| try testing.expectEqual(case[1], findCollision(case[0], &names_of));
}

test "a Host or Match line takes the place of a computer exactly when ssh applies it to it" {
    var td = try testdir.make();
    defer td.remove();
    var path_buf: sys.PathBuf = undefined;
    const config = try sys.pathZ(&path_buf, "{s}/config", .{td.path()});
    for ([_][]const u8{
        "Host *.devbox",
        "Host *.devbox !api.devbox",
        // A comment starts where a word would, and says nothing.
        "Host *.devbox # leave !api.devbox for later",
        "Host *.devbox #!api.devbox",
        "Host web.devbox # api.devbox",
        "Host web.devbox #api.devbox",
        "Host *.devbox\t# !api.devbox",
        // In a word or in quotes, `#` is one of its letters.
        "Host a#b api.devbox",
        "Host \"a\"#b api.devbox",
        "Host \"# a\" api.devbox",
        "Host *.devbox \"#\" !api.devbox",
        "Match host *.devbox # !api.devbox",
        "Match originalhost web.devbox # host api.devbox",
        "Match host *.devbox,!api.devbox",
        // Quotes of either kind come off a word or a part of it, and an escape keeps a space in one.
        "Host 'api.devbox'",
        "Host api\".dev\"box",
        "Host \"api\".devbox",
        "Host web\\ x api.devbox",
        "Host 'a #b' api.devbox",
        "Host \\'api.devbox",
        "Host api\\.devbox",
        "Match host=\"web.devbox,api.devbox\"",
        // A `=` parts the keyword from its words, and no name from another.
        "Host = api.devbox",
        "Host a=api.devbox",
    }) |line| {
        var text_buf: [256]u8 = undefined;
        const text = try std.fmt.bufPrint(&text_buf, "{s}\n  User applied\n", .{line});
        try writeFile(config, text, 0o600);
        var out: [16384]u8 = undefined;
        const said = try effective.run(testing.allocator, &out, "/usr/bin/ssh", &.{ "-F", config, "api.devbox" });
        const applied = std.mem.indexOf(u8, said, "\nuser applied\n") != null;
        testing.expectEqual(applied, findCollision(text, &.{"api.devbox"}) != null) catch |err| {
            std.debug.print("ssh applies `{s}`: {}\n", .{ line, applied });
            return err;
        };
    }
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

/// The includes of the local and the remote entries of `data` stand so in the settings `file`, and
/// `whole` is what is said of the two together.
fn expectIncluded(file: [:0]const u8, data: []const u8, local: State, remote: State, whole: State) !void {
    var got = try ravineState(testing.allocator, file, data);
    defer got.deinit(testing.allocator);
    try testing.expectEqual(local, got.local);
    try testing.expectEqual(remote, got.remote);
    try testing.expectEqual(whole, got.state);
}

test "ravineState reports both local and remote includes as first when they lead the file" {
    var td = try testdir.make();
    defer td.remove();
    var dir_buf: sys.PathBuf = undefined;
    const dir = try sys.pathZ(&dir_buf, "{s}/.ssh", .{td.path()});
    try sys.mkdirPrivate(dir);
    var file_buf: sys.PathBuf = undefined;
    const file = try sys.pathZ(&file_buf, "{s}/config", .{dir});

    const data = "/Users/me/Library/Application Support/Ravine";
    const local = data ++ "/ssh/config";
    const remote = data ++ "/ssh/remote.conf";
    try expectIncluded(file, data, .absent, .absent, .absent);

    try testing.expect(try installAll(testing.allocator, dir, "config", &.{ local, remote }, &.{}));
    try expectIncluded(file, data, .first, .first, .first);

    // Only the local include installed: remote is absent.
    try writeFile(file, "Include \"" ++ local ++ "\"\nHost prod\n", 0o600);
    try expectIncluded(file, data, .first, .absent, .absent);

    // Remote include placed inside a Host block is misplaced, not active.
    try writeFile(file, "Include \"" ++ local ++ "\"\nHost prod\n  Include \"" ++ remote ++ "\"\n", 0o600);
    try expectIncluded(file, data, .first, .misplaced, .misplaced);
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
        .{ .text = "Match host = main\n", .at = 2 },
        .{ .text = "Match host 'main'\n", .at = 2 },
        .{ .text = "Match exec test=1 host main\n", .at = 2 },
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

test "a host named in a file the settings include is taken exactly when ssh applies it" {
    var td = try testdir.make();
    defer td.remove();
    var dir_buf: sys.PathBuf = undefined;
    const dir = try sys.pathZ(&dir_buf, "{s}/.ssh", .{td.path()});
    var sub_buf: sys.PathBuf = undefined;
    for ([_][]const u8{ ".ssh", ".ssh/config.d", ".ssh/config.d/deep", ".ssh/.kept", "elsewhere", "elsewhere/ssh" }) |sub| {
        try sys.mkdirPrivate(try sys.pathZ(&sub_buf, "{s}/{s}", .{ td.path(), sub }));
    }
    // An absolute path: ssh takes `~` for the home directory of whoever runs the test.
    var deeper_buf: [sys.path_max + 64]u8 = undefined;
    const deeper = try std.fmt.bufPrint(&deeper_buf, "Include {s}/.ssh/config.d/work\n", .{td.path()});
    const files = [_][2][]const u8{
        .{ ".ssh/config.d/work", "Host prod\n  User applied\n" },
        .{ ".ssh/config.d/home.conf", "Host nas\n  User applied\n" },
        .{ ".ssh/config.d/deep/more", deeper },
        .{ ".ssh/config.d/.hidden", "Host secret\n  User applied\n" },
        .{ ".ssh/.kept/one", "Host kept\n  User applied\n" },
        .{ ".ssh/round", "Include round\n" },
        .{ "elsewhere/ssh/spaced name", "Host spaced\n  User applied\n" },
        // Ravine's own files name every computer, and take the place of none.
        .{ "elsewhere/ssh/ravine.conf", ravine_conf_header ++ "Include config\n" },
        .{ "elsewhere/ssh/config", managed_header ++ "\nHost main\n  User ravine\n" },
    };
    for (files) |file| try testdir.writeFile(td.path(), file[0], file[1]);
    var cfg_buf: sys.PathBuf = undefined;
    const cfg = try sys.pathZ(&cfg_buf, "{s}/config", .{dir});
    const aliases = [_][]const u8{ "prod", "nas", "secret", "kept", "spaced", "try-bun" };
    var spaced_buf: [sys.path_max + 64]u8 = undefined;
    var many_buf: [sys.path_max + 64]u8 = undefined;
    var single_buf: [sys.path_max + 64]u8 = undefined;
    var escaped_buf: [sys.path_max + 64]u8 = undefined;
    for ([_][]const u8{
        "Include config.d/work",
        "Include config.d/*",
        "Include config.d/*.conf",
        "Include config.d/??rk nothing-here",
        "Include config.d/[a-m]*",
        "Include=config.d/deep/more",
        "Include ~/.ssh/config.d/work",
        "include */one .*/one",
        "Include .ssh/config.d/work",
        "Host other\n  Include config.d/deep/*",
        try std.fmt.bufPrint(&spaced_buf, "Include \"{s}/elsewhere/ssh/spaced name\"", .{td.path()}),
        try std.fmt.bufPrint(&many_buf, "Include {s}/elsewhere/*/spaced* config.d/w* # config.d/home.conf", .{td.path()}),
        try std.fmt.bufPrint(&single_buf, "Include '{s}/elsewhere/ssh/spaced name'", .{td.path()}),
        try std.fmt.bufPrint(&escaped_buf, "Include {s}/elsewhere/ssh/spaced\\ n?me", .{td.path()}),
        "# Include config.d/work",
    }) |line| {
        errdefer std.debug.print("settings: {s}\n", .{line});
        try writeFile(cfg, line, 0o600);
        var taken: [aliases.len]bool = undefined;
        try aliasCollisions(testing.allocator, cfg, &aliases, &taken);
        for (aliases, taken) |alias, is_taken| {
            errdefer std.debug.print("host: {s}\n", .{alias});
            // What this ssh does with the settings, its home directory being the test's.
            var body_buf: [2 * sys.path_max]u8 = undefined;
            const applied = applied: {
                var out: [16384]u8 = undefined;
                // The paths written with a quote or an escape are whole already.
                const text = if (std.mem.indexOfAny(u8, line, "'\\") != null) line else try inHome(&body_buf, td.path(), line);
                try testdir.writeFile(td.path(), "asked", text);
                var asked_buf: sys.PathBuf = undefined;
                const asked = try sys.pathZ(&asked_buf, "{s}/asked", .{td.path()});
                const said = try effective.run(testing.allocator, &out, "/usr/bin/ssh", &.{ "-F", asked, alias });
                break :applied std.mem.indexOf(u8, said, "\nuser applied\n") != null;
            };
            // An `Include` inside a block applies under a condition: the names in it are taken all the same.
            if (std.mem.startsWith(u8, line, "Host other")) {
                try testing.expectEqual(std.mem.eql(u8, alias, "prod"), is_taken);
            } else try testing.expectEqual(applied, is_taken);
        }
    }

    // Settings that include themselves are read to a depth, as ssh does, and Ravine's own are passed
    // over under any name.
    try writeFile(cfg, try std.fmt.bufPrint(&many_buf, "Include {s}/elsewhere/ssh/ravine.conf\nInclude round config.d/work", .{td.path()}), 0o600);
    var taken: [2]bool = undefined;
    try aliasCollisions(testing.allocator, cfg, &.{ "main", "prod" }, &taken);
    try testing.expectEqual([_]bool{ false, true }, taken);
    try testing.expectError(error.AliasCollision, checkAliases(testing.allocator, cfg, &.{ "main", "prod" }));
    var data_buf: sys.PathBuf = undefined;
    const data = try sys.pathZ(&data_buf, "{s}/elsewhere", .{td.path()});
    try writeFile(cfg, "Include config.d/work\n", 0o600);
    try testing.expect(try installRavine(testing.allocator, cfg, data));
    try testdir.writeFile(td.path(), "elsewhere/ssh/config", managed_header ++ "\nHost prod\n  User ravine\n");
    try testing.expectError(error.AliasCollision, installRavine(testing.allocator, cfg, data));
}

/// `line` as an ssh whose home directory is not `home` reads it from a file given with `-F`: each path
/// that is relative, or begins with `~`, written whole.
fn inHome(out: []u8, home: []const u8, line: []const u8) ![]const u8 {
    var w: std.Io.Writer = .fixed(out);
    var it = std.mem.tokenizeAny(u8, line, " ");
    var after_include = false;
    var quoted = false;
    while (it.next()) |word| {
        // A path between quotes is whole already, and may hold spaces.
        if (quoted or word[0] == '"') {
            quoted = !std.mem.endsWith(u8, word, "\"");
            try w.print("{s} ", .{word});
            continue;
        }
        const is_include = std.ascii.eqlIgnoreCase(word, "include");
        if (after_include and std.mem.startsWith(u8, word, "~/")) {
            try w.print("{s}/{s} ", .{ home, word[2..] });
        } else if (std.mem.startsWith(u8, word, "Include=")) {
            try w.print("Include {s}/.ssh/{s} ", .{ home, word["Include=".len..] });
        } else if (after_include and word[0] != '/' and word[0] != '#') {
            try w.print("{s}/.ssh/{s} ", .{ home, word });
        } else try w.print("{s} ", .{word});
        if (word[0] == '#') after_include = false;
        if (is_include or std.mem.endsWith(u8, word, "Include")) after_include = true;
    }
    return w.buffered();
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

test "the line is taken out under either name of a data directory that is a link, whichever was given" {
    var td = try testdir.make();
    defer td.remove();
    var dir_buf: sys.PathBuf = undefined;
    const dir = try sys.pathZ(&dir_buf, "{s}/.ssh", .{td.path()});
    try sys.mkdirPrivate(dir);
    var cfg_buf: sys.PathBuf = undefined;
    const cfg = try sys.pathZ(&cfg_buf, "{s}/config", .{dir});
    var there_buf: sys.PathBuf = undefined;
    try sys.mkdirPrivate(try sys.pathZ(&there_buf, "{s}/other-drive", .{td.path()}));
    var real_buf: [sys.path_max]u8 = undefined;
    const there = try sys.realpath(try sys.pathZ(&there_buf, "{s}/other-drive", .{td.path()}), &real_buf);
    var link_buf: sys.PathBuf = undefined;
    const link = try sys.pathZ(&link_buf, "{s}/Ravine", .{td.path()});
    try testing.expectEqual(@as(c_int, 0), std.c.symlink((try sys.pathZ(&there_buf, "{s}", .{there})).ptr, link.ptr));
    // The app writes the line with the resolved path, `ravine ssh-install` with the one it is given.
    for ([_][]const u8{ there, link }) |installed| {
        for ([_][]const u8{ there, link }) |removed| {
            errdefer std.debug.print("added for {s}, taken out for {s}\n", .{ installed, removed });
            try writeFile(cfg, "Host prod\n", 0o600);
            try testing.expect(try installRavine(testing.allocator, cfg, installed));
            // The resolved path is not known to be another name of the link: the app gives both.
            if (std.mem.eql(u8, removed, there) and std.mem.eql(u8, installed, link)) continue;
            try testing.expect(try uninstallRavine(testing.allocator, cfg, removed));
            const got = try readAll(cfg);
            defer testing.allocator.free(got);
            try testing.expectEqualStrings("Host prod\n", got);
            try testing.expect(!try uninstallRavine(testing.allocator, cfg, removed));
        }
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

    // 4. Trailing form feed is stripped as OpenSSH does (`Host main\f` still collides).
    try writeFile(local_path, managed_header ++ "\nHost main\n  User ravine\n", 0o600);
    try writeFile(cfg, "Host main\x0c\n  HostName 10.0.0.40\n", 0o600);
    try testing.expectError(error.AliasCollision, installRavine(testing.allocator, cfg, data));
}
