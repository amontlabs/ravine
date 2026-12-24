//! The hosts a client reaches beside this machine (`multi-host-fleet`, `reaching-a-host`): a
//! list the `ravine` command and the app keep in `{data}/hosts.json`, each a name, the word `ssh`
//! is given to reach it, and the data directory of the engine there when it is not the default.
//! Nothing of it reaches an engine: every host runs its own engine, with its own secrets and
//! record, and the list only says where each one is.
//!
//! The target and the remote data directory become words of an `ssh` command line, and the
//! directory a word the remote shell reads. Each is held to a small set of characters here,
//! when it is added and again when the file is read: nothing is quoted or escaped.

const std = @import("std");
const sys = @import("sys.zig");

/// The file of the list, in the data directory.
pub const file_name = "hosts.json";
/// The lock file beside `hosts.json`, held exclusively around load-modify-save by both `ravine`
/// and the Mac app so concurrent writers never overwrite one another's changes.
pub const lock_file_name = ".hosts.json.lock";
/// The start of the name of the file a new list is written in before it is renamed to `file_name`. An
/// engine that starts removes the new files of its own from the data directory (`sys.removeNewFiles`),
/// while another process may be saving the list: this one is not of those.
const new_file_prefix = ".hosts.json.new-";
/// The name this machine has in a list of hosts. No host is registered under it.
pub const local_name = "local";

pub const name_max = 32;
pub const target_max = 255;
pub const remote_data_max = 512;
pub const meta_max = 32;
/// The most hosts the list holds.
pub const hosts_max = 64;
/// The largest file read.
const file_max = 256 * 1024;
/// The form of the file.
const form: u32 = 1;

/// A host's name: 1 to 32 bytes of lowercase letters, digits and `-`, beginning with a letter,
/// as a computer's name, so that `name.host` is a word ssh takes as a host. Never `local` or
/// `localhost`, which name this machine.
pub fn validName(s: []const u8) bool {
    if (s.len == 0 or s.len > name_max) return false;
    if (!std.ascii.isLower(s[0])) return false;
    for (s) |ch| {
        if (!(std.ascii.isLower(ch) or std.ascii.isDigit(ch) or ch == '-')) return false;
    }
    return !isThisMachine(s);
}

fn isThisMachine(name: []const u8) bool {
    return std.mem.eql(u8, name, local_name) or std.mem.eql(u8, name, "localhost");
}

fn targetChar(ch: u8) bool {
    return std.ascii.isAlphanumeric(ch) or ch == '.' or ch == '-' or ch == '_';
}

/// What `ssh` is given to reach a host: `host` or `user@host`, each part letters, digits, `.`,
/// `_` and `-`, neither beginning with `-`, so that it is never read as an option of ssh, and
/// holds no space, quote, wildcard or `%`.
pub fn validSshTarget(s: []const u8) bool {
    if (s.len == 0 or s.len > target_max) return false;
    var parts = std.mem.splitScalar(u8, s, '@');
    const first = parts.next() orelse return false;
    const second = parts.next();
    if (parts.next() != null) return false;
    for ([_]?[]const u8{ first, second }) |maybe| {
        const part = maybe orelse continue;
        if (part.len == 0 or part[0] == '-' or part[0] == '.') return false;
        for (part) |ch| {
            if (!targetChar(ch)) return false;
        }
    }
    return true;
}

/// The data directory of the engine on a host: an absolute path of letters, digits, `.`, `_`,
/// `-` and `/`, with no empty, `.` or `..` part and no part beginning with `-`. The remote shell
/// reads it as one word, and `ravine` there never as a flag.
pub fn validRemoteData(s: []const u8) bool {
    if (s.len < 2 or s.len > remote_data_max or s[0] != '/') return false;
    if (s[s.len - 1] == '/') return false;
    var it = std.mem.splitScalar(u8, s[1..], '/');
    while (it.next()) |part| {
        if (part.len == 0 or part[0] == '-') return false;
        if (std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return false;
        for (part) |ch| {
            if (!targetChar(ch)) return false;
        }
    }
    return true;
}

/// What a host said of itself, kept to show it: a word such as `linux` or `x86_64`.
pub fn validMeta(s: []const u8) bool {
    if (s.len == 0 or s.len > meta_max) return false;
    for (s) |ch| {
        if (!targetChar(ch)) return false;
    }
    return true;
}

pub const Host = struct {
    name: []const u8,
    ssh_target: []const u8,
    /// The engine's data directory on the host; null for the default one there.
    remote_data_dir: ?[]const u8 = null,
    /// The `ravine` program's absolute path on the host; null runs bare `ravine` on PATH.
    remote_ravine_path: ?[]const u8 = null,
    added_at_ns: i64,
    /// When the host's engine last answered; null when it never did.
    last_seen_ns: ?i64 = null,
    /// What the host last said it is, kept to show while it does not answer.
    arch: ?[]const u8 = null,
    os: ?[]const u8 = null,

    pub fn valid(h: *const Host) bool {
        if (h.fault() != null) return false;
        if (h.arch) |a| if (!validMeta(a)) return false;
        if (h.os) |o| if (!validMeta(o)) return false;
        return true;
    }

    /// What of the host, as a person gives it, no list takes; null when it may be registered.
    pub fn fault(h: *const Host) ?Fault {
        if (isThisMachine(h.name)) return .reserved_name;
        if (!validName(h.name)) return .invalid_name;
        if (!validSshTarget(h.ssh_target)) return .invalid_ssh_target;
        if (h.remote_data_dir) |d| if (!validRemoteData(d)) return .invalid_remote_data_dir;
        if (h.remote_ravine_path) |p| if (!validRemoteData(p)) return .invalid_remote_ravine_path;
        return null;
    }
};

pub const Fault = enum { reserved_name, invalid_name, invalid_ssh_target, invalid_remote_data_dir, invalid_remote_ravine_path };

/// A computer as the command line and ssh name it: `api` on this machine, `api.devbox` on the
/// host `devbox`.
pub const Address = struct {
    name: []const u8,
    /// The host after the dot; null for a word with no dot, which is always this machine.
    host: ?[]const u8,
};

/// Reads `api` or `api.devbox`. Null for a word with more than one dot, an empty half, or a
/// host half that is no host's name. The computer's half is the caller's to check.
pub fn splitAddress(word: []const u8) ?Address {
    const dot = std.mem.indexOfScalar(u8, word, '.') orelse return .{ .name = word, .host = null };
    const name = word[0..dot];
    const host = word[dot + 1 ..];
    if (name.len == 0 or !validName(host)) return null;
    return .{ .name = name, .host = host };
}

pub const LoadError = error{
    /// The file is there and is not a list this version reads: it is left as it is.
    Damaged,
    ReadFailed,
    NameTooLong,
    OutOfMemory,
};

pub const AddError = error{ Invalid, Duplicate, Full, OutOfMemory };

/// `NotFlushed`: the list is in place, and its name in the directory may not be on the disk: a power
/// cut can put the older list back. After any other error the list is as it was.
pub const SaveError = error{ NotFlushed, WriteFailed, NameTooLong, OutOfMemory };

/// Exclusive advisory lock on `{data}/.hosts.json.lock`, serializing read-modify-write across
/// `ravine` and the Mac app. Released on `release` (or when the process ends).
pub const Lock = struct {
    inner: sys.FileLock,

    pub fn acquire(data: []const u8) error{ WriteFailed, NameTooLong }!Lock {
        var dir_buf: sys.PathBuf = undefined;
        const dir = try sys.pathZ(&dir_buf, "{s}", .{std.mem.trimEnd(u8, data, "/")});
        try sys.mkdirPrivate(dir);
        var lock_buf: sys.PathBuf = undefined;
        const path = try sys.pathZ(&lock_buf, "{s}/{s}", .{ dir, lock_file_name });
        return .{ .inner = sys.FileLock.acquire(path, true) catch |err| switch (err) {
            error.NameTooLong => return error.NameTooLong,
            error.AlreadyLocked, error.LockFailed => return error.WriteFailed,
        } };
    }

    pub fn release(self: Lock) void {
        var held = self.inner;
        held.release();
    }
};

/// The file as it is written.
const File = struct {
    v: u32,
    hosts: []const Host,
};

/// The list, read whole and written whole.
pub const Registry = struct {
    arena: std.heap.ArenaAllocator,
    hosts: std.ArrayList(Host) = .empty,
    /// Whether these are all the hosts the file names. A list read without some of them is shown and
    /// never written: what was typed there would be lost.
    whole: bool = true,

    pub fn init(gpa: std.mem.Allocator) Registry {
        return .{ .arena = .init(gpa) };
    }

    pub fn deinit(self: *Registry) void {
        self.arena.deinit();
    }

    /// The list of the data directory `data`, held to be whole: empty when no file is there yet.
    pub fn load(gpa: std.mem.Allocator, data: []const u8) LoadError!Registry {
        var self = try read(gpa, data);
        if (self.whole) return self;
        self.deinit();
        return error.Damaged;
    }

    /// `load`, without the hosts of the file that no list holds: one named twice, or by a word ssh
    /// would read as more than a host, and those past `hosts_max`.
    pub fn read(gpa: std.mem.Allocator, data: []const u8) LoadError!Registry {
        var self: Registry = .init(gpa);
        errdefer self.deinit();
        const a = self.arena.allocator();
        var path_buf: sys.PathBuf = undefined;
        const path = try sys.pathZ(&path_buf, "{s}/{s}", .{ std.mem.trimEnd(u8, data, "/"), file_name });
        const text = sys.readFileAlloc(a, path, file_max) catch |err| switch (err) {
            error.NotFound => return self,
            error.OutOfMemory => return error.OutOfMemory,
            error.NameTooLong => return error.NameTooLong,
            error.TooLarge => return error.Damaged,
            error.AccessDenied, error.OpenFailed, error.AlreadyExists, error.ReadFailed => return error.ReadFailed,
        };
        const obj = try objectOf(a, text);
        if (try optInt(obj, "v") != form) return error.Damaged;
        const items = switch (obj.get("hosts") orelse return error.Damaged) {
            .array => |arr| arr.items,
            .null, .bool, .integer, .float, .number_string, .string, .object => return error.Damaged,
        };
        for (items) |item| {
            const h = hostOf(item) catch |err| switch (err) {
                error.Damaged => {
                    self.whole = false;
                    continue;
                },
            };
            if (h.fault() == null and self.find(h.name) == null and self.hosts.items.len < hosts_max) {
                try self.hosts.append(a, h);
            } else self.whole = false;
        }
        return self;
    }

    /// Parsed through `std.json.Value` rather than generic struct deserialization so
    /// `libravine_client.a` does not pull in `f128` compiler-rt symbols from `sliceToInt`.
    fn objectOf(a: std.mem.Allocator, text: []const u8) error{ Damaged, OutOfMemory }!std.json.ObjectMap {
        const root = std.json.parseFromSliceLeaky(std.json.Value, a, text, .{ .allocate = .alloc_always }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Overflow, error.InvalidCharacter, error.UnexpectedToken, error.InvalidNumber, error.InvalidEnumTag => return error.Damaged,
            error.DuplicateField, error.UnknownField, error.MissingField, error.LengthMismatch, error.SyntaxError => return error.Damaged,
            error.UnexpectedEndOfInput, error.BufferUnderrun, error.ValueTooLong => return error.Damaged,
        };
        return switch (root) {
            .object => |o| o,
            .null, .bool, .integer, .float, .number_string, .string, .array => error.Damaged,
        };
    }

    /// Reads one entry of the file. `added_at_ns` left out is 0, and a word of what the host is
    /// that does not read is left out: it is only shown, and costs no host.
    fn hostOf(entry: std.json.Value) error{Damaged}!Host {
        const obj = switch (entry) {
            .object => |o| o,
            .null, .bool, .integer, .float, .number_string, .string, .array => return error.Damaged,
        };
        return .{
            .name = try reqStr(obj, "name"),
            .ssh_target = try reqStr(obj, "ssh_target"),
            .remote_data_dir = try optStr(obj, "remote_data_dir"),
            .remote_ravine_path = try optStr(obj, "remote_ravine_path"),
            .added_at_ns = try optInt(obj, "added_at_ns") orelse 0,
            .last_seen_ns = try optInt(obj, "last_seen_ns"),
            .arch = meta(obj, "arch"),
            .os = meta(obj, "os"),
        };
    }

    fn reqStr(obj: std.json.ObjectMap, key: []const u8) error{Damaged}![]const u8 {
        const val = obj.get(key) orelse return error.Damaged;
        return switch (val) {
            .string => |s| s,
            .null, .bool, .integer, .float, .number_string, .array, .object => error.Damaged,
        };
    }

    fn optStr(obj: std.json.ObjectMap, key: []const u8) error{Damaged}!?[]const u8 {
        const val = obj.get(key) orelse return null;
        return switch (val) {
            .null => null,
            .string => |s| s,
            .bool, .integer, .float, .number_string, .array, .object => error.Damaged,
        };
    }

    fn meta(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
        const word = optStr(obj, key) catch |err| switch (err) {
            error.Damaged => return null,
        } orelse return null;
        return if (validMeta(word)) word else null;
    }

    fn optInt(obj: std.json.ObjectMap, key: []const u8) error{Damaged}!?i64 {
        const val = obj.get(key) orelse return null;
        return switch (val) {
            .null => null,
            .integer => |n| n,
            .bool, .float, .number_string, .string, .array, .object => error.Damaged,
        };
    }

    pub fn find(self: *const Registry, name: []const u8) ?*Host {
        for (self.hosts.items) |*h| {
            if (std.mem.eql(u8, h.name, name)) return h;
        }
        return null;
    }

    /// Adds `host`, whose texts are copied.
    pub fn add(self: *Registry, host: Host) AddError!void {
        if (!host.valid()) return error.Invalid;
        if (self.find(host.name) != null) return error.Duplicate;
        if (self.hosts.items.len == hosts_max) return error.Full;
        const a = self.arena.allocator();
        var copy = host;
        copy.name = try a.dupe(u8, host.name);
        copy.ssh_target = try a.dupe(u8, host.ssh_target);
        if (host.remote_data_dir) |d| copy.remote_data_dir = try a.dupe(u8, d);
        if (host.remote_ravine_path) |p| copy.remote_ravine_path = try a.dupe(u8, p);
        if (host.arch) |t| copy.arch = try a.dupe(u8, t);
        if (host.os) |t| copy.os = try a.dupe(u8, t);
        try self.hosts.append(a, copy);
    }

    /// Takes the host `name` out of the list; false when it holds none.
    pub fn remove(self: *Registry, name: []const u8) bool {
        for (self.hosts.items, 0..) |*h, i| {
            if (!std.mem.eql(u8, h.name, name)) continue;
            _ = self.hosts.orderedRemove(i);
            return true;
        }
        return false;
    }

    /// Notes that the host `name` answered at `now_ns`, and what it said it is. A word that is
    /// none `validMeta` takes is not kept.
    pub fn seen(self: *Registry, name: []const u8, now_ns: i64, os: ?[]const u8, arch: ?[]const u8) error{OutOfMemory}!void {
        const h = self.find(name) orelse return;
        const a = self.arena.allocator();
        h.last_seen_ns = now_ns;
        if (os) |t| if (validMeta(t)) {
            h.os = try a.dupe(u8, t);
        };
        if (arch) |t| if (validMeta(t)) {
            h.arch = try a.dupe(u8, t);
        };
    }

    /// Writes the list as `hosts.json` of `data`, in place of any older one: a new file beside
    /// it, private to the user, flushed, then renamed over it. The directory is made, private to
    /// the user, when it is not there; its parent must be. The caller holds `Lock`: a new file that
    /// is there already was left by a save that was stopped, and is removed.
    pub fn save(self: *const Registry, gpa: std.mem.Allocator, data: []const u8) SaveError!void {
        return self.saveWith(&sys.real, gpa, data);
    }

    /// `save`, on the machine `ops`.
    fn saveWith(self: *const Registry, ops: *const sys.Sys, gpa: std.mem.Allocator, data: []const u8) SaveError!void {
        var dir_buf: sys.PathBuf = undefined;
        const dir = try sys.pathZ(&dir_buf, "{s}", .{std.mem.trimEnd(u8, data, "/")});
        var aw: std.Io.Writer.Allocating = .init(gpa);
        defer aw.deinit();
        var jw: std.json.Stringify = .{ .writer = &aw.writer, .options = .{ .whitespace = .indent_2 } };
        const file: File = .{ .v = form, .hosts = self.hosts.items };
        jw.write(file) catch |err| switch (err) {
            // The writer writes into memory: it fails only when there is none.
            error.WriteFailed => return error.OutOfMemory,
        };
        aw.writer.writeAll("\n") catch |err| switch (err) {
            error.WriteFailed => return error.OutOfMemory,
        };
        try ops.mkdirPrivate(dir);
        ops.removeNewFilesOf(gpa, new_file_prefix, dir) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.NameTooLong => return error.NameTooLong,
            // One that stays is read by nobody.
            error.NotFound, error.AccessDenied, error.OpenFailed, error.AlreadyExists, error.WriteFailed => {},
        };
        try ops.replaceFileThrough(new_file_prefix, dir, file_name, aw.written());
        ops.flushDir(dir) catch |err| switch (err) {
            error.WriteFailed => return error.NotFlushed,
        };
    }
};

/// A change to the list as the app asks for it, `{"change":"<what>","host":{...}}`: the host is
/// an entry as the file holds it.
pub const Change = struct {
    what: What,
    host: Host,

    pub const What = enum { check, add, remove, seen, update_path };

    /// The texts of the change are of `arena`.
    pub fn parse(arena: std.mem.Allocator, text: []const u8) error{ Damaged, OutOfMemory }!Change {
        const obj = try Registry.objectOf(arena, text);
        return .{
            .what = std.meta.stringToEnum(What, try Registry.reqStr(obj, "change")) orelse return error.Damaged,
            .host = try Registry.hostOf(obj.get("host") orelse return error.Damaged),
        };
    }
};

const testing = std.testing;
const testdir = @import("testdir.zig");
const sim_sys = @import("sim_sys.zig");

test "a host's name is a computer's name, and never this machine's" {
    for ([_][]const u8{ "devbox", "a", "mac-mini", "h2", "x-" }) |ok| try testing.expect(validName(ok));
    const bad = [_][]const u8{
        "",       "local",                             "localhost", "Devbox", "1box",  "-x",    "dev.box", "dev box", "dev_box",
        "dev*",   "dev?",                              "!dev",      "dev\n",  "dev/x", "dev@x",
        "é",
        "a\x00b", &@as([name_max + 1]u8, @splat('a')),
    };
    for (bad) |s| try testing.expect(!validName(s));
}

test "an ssh target is a host or user@host, and never an option, a pattern or two words" {
    for ([_][]const u8{ "devbox", "me@devbox", "me@10.0.0.7", "dev-box.tail1234.ts.net", "_svc@h", "a.b@c.d" }) |ok| try testing.expect(validSshTarget(ok));
    const bad = [_][]const u8{
        "",                                    "-oProxyCommand=x", "me@-oProxyCommand=x", "-l@host", "me@", "@host",   "a@b@c",
        "host name",                           "host\nx",          "host;id",             "host$x",  "h*",  "h?",      "h%h",
        "ssh://me@host:22",                    "host:22",          "[::1]",               "h'x",     "h\"", ".hidden", "me@.h",
        "h\x00",
        "é",
        &@as([target_max + 1]u8, @splat('a')),
    };
    for (bad) |s| try testing.expect(!validSshTarget(s));
}

test "a remote data directory is one absolute word the remote shell reads as it is" {
    for ([_][]const u8{ "/srv/ravine", "/home/me/.local/share/ravine", "/a", "/a-b/c_d/e.f" }) |ok| try testing.expect(validRemoteData(ok));
    const bad = [_][]const u8{
        "",      "/",      "relative", "~/ravine", "/a/",    "/a//b",  "/a/../b", "/a/./b",  "/a b",
        "/a;id", "/a$(x)", "/a`x`",    "/a'b",     "/a\"b",  "/a\\b",  "/a|b",    "/a&b",    "/a>b",
        "/a*",   "/a?",    "/a\nb",    "/a\tb",    "/-data", "/a/-rf", "/a#b",    "/a\x00b",
        "/é",
        "/a%b",  "/a=b",   "/a:b",     "/a@b",     "/a+b",   "/a,b",   "/a!b",    "/a(b)",   &(.{'/'} ++ @as([remote_data_max]u8, @splat('a'))),
    };
    for (bad) |s| try testing.expect(!validRemoteData(s));
}

test "a word with no dot is a computer of this machine, and name.host one of a host" {
    const bare = splitAddress("api").?;
    try testing.expectEqualStrings("api", bare.name);
    try testing.expect(bare.host == null);
    const remote = splitAddress("api.devbox").?;
    try testing.expectEqualStrings("api", remote.name);
    try testing.expectEqualStrings("devbox", remote.host.?);
    // An id is addressed the same way.
    try testing.expectEqualStrings("12", splitAddress("12.devbox").?.name);
    // This machine is never named after a dot, and a host's half is held to a host's name.
    for ([_][]const u8{ "api.local", "api.localhost", "api.", ".devbox", ".", "a.b.c", "api.Dev", "api.dev box", "api.-x", "api.*" }) |bad| {
        try testing.expect(splitAddress(bad) == null);
    }
}

test "a word of what a host is that does not read is dropped, and the list is read all the same" {
    var td = try testdir.make();
    defer td.remove();
    const entry = "{\"name\":\"evil\",\"ssh_target\":\"me@evil\",\"added_at_ns\":1,\"last_seen_ns\":3,";
    const good = "{\"name\":\"good\",\"ssh_target\":\"me@good\",\"added_at_ns\":2,\"os\":\"linux\",\"arch\":\"x86_64\"}";
    for ([_][]const u8{ "\"x86_64!\"", "\"\"", "\"a b\"", "\"" ++ @as([meta_max + 1]u8, @splat('a')) ++ "\"", "7", "[]" }) |bad| {
        for ([_][2][]const u8{ .{ bad, "\"linux\"" }, .{ "\"linux\"", bad } }, 0..) |words, bad_os| {
            var text_buf: [1024]u8 = undefined;
            const text = try std.fmt.bufPrint(&text_buf, "{{\"v\":{d},\"hosts\":[{s}\"arch\":{s},\"os\":{s}}},{s}]}}", .{ form, entry, words[0], words[1], good });
            try testdir.writeFile(td.path(), file_name, text);
            var reg = try Registry.load(testing.allocator, td.path());
            defer reg.deinit();
            const evil = reg.find("evil").?;
            try testing.expectEqual(@as(?i64, 3), evil.last_seen_ns);
            try testing.expectEqual(bad_os == 1, evil.os == null);
            try testing.expectEqual(bad_os == 0, evil.arch == null);
            try testing.expectEqualStrings("x86_64", reg.find("good").?.arch.?);
            // Written again, the word is gone.
            try reg.save(testing.allocator, td.path());
            var again = try Registry.load(testing.allocator, td.path());
            defer again.deinit();
            try testing.expectEqual(@as(usize, 2), again.hosts.items.len);
        }
    }
    // What else is bad still refuses the list.
    try testdir.writeFile(td.path(), file_name, "{\"v\":1,\"hosts\":[{\"name\":\"evil\",\"ssh_target\":\"-oProxyCommand=x\",\"added_at_ns\":1}]}");
    try testing.expectError(error.Damaged, Registry.load(testing.allocator, td.path()));
}

test "the list is written whole, private, and read back as it was" {
    var td = try testdir.make();
    defer td.remove();
    const dir = td.path();
    {
        // No file yet: an empty list, and none is written by reading.
        var none = try Registry.load(testing.allocator, dir);
        defer none.deinit();
        try testing.expectEqual(@as(usize, 0), none.hosts.items.len);
        const left = try sys.listDir(testing.allocator, dir);
        defer sys.freeNames(testing.allocator, left);
        try testing.expectEqual(@as(usize, 0), left.len);
    }
    var reg: Registry = .init(testing.allocator);
    defer reg.deinit();
    try reg.add(.{ .name = "devbox", .ssh_target = "me@devbox.ts.net", .remote_data_dir = "/srv/ravine", .added_at_ns = 1_765_000_000_000_000_001 });
    try reg.add(.{ .name = "mini", .ssh_target = "mini", .added_at_ns = 7 });
    try reg.seen("devbox", 1_765_000_000_000_000_500, "linux", "x86_64");
    try reg.save(testing.allocator, dir);

    var file_buf: sys.PathBuf = undefined;
    const file = try sys.pathZ(&file_buf, "{s}/{s}", .{ dir, file_name });
    try testing.expectEqual(@as(u32, 0o600), (try sys.stat(file)).mode & 0o777);
    // One file: the new one took the old one's place by a rename.
    const left = try sys.listDir(testing.allocator, dir);
    defer sys.freeNames(testing.allocator, left);
    try testing.expectEqual(@as(usize, 1), left.len);

    var back = try Registry.load(testing.allocator, dir);
    defer back.deinit();
    try testing.expectEqual(@as(usize, 2), back.hosts.items.len);
    const devbox = back.find("devbox").?;
    try testing.expectEqualStrings("me@devbox.ts.net", devbox.ssh_target);
    try testing.expectEqualStrings("/srv/ravine", devbox.remote_data_dir.?);
    try testing.expectEqual(@as(i64, 1_765_000_000_000_000_001), devbox.added_at_ns);
    try testing.expectEqual(@as(?i64, 1_765_000_000_000_000_500), devbox.last_seen_ns);
    try testing.expectEqualStrings("linux", devbox.os.?);
    try testing.expectEqualStrings("x86_64", devbox.arch.?);
    const mini = back.find("mini").?;
    try testing.expect(mini.remote_data_dir == null);
    try testing.expectEqual(@as(?i64, null), mini.last_seen_ns);

    // Removed, written and read again.
    try testing.expect(back.remove("devbox"));
    try testing.expect(!back.remove("devbox"));
    try back.save(testing.allocator, dir);
    var after = try Registry.load(testing.allocator, dir);
    defer after.deinit();
    try testing.expectEqual(@as(usize, 1), after.hosts.items.len);
    try testing.expect(after.find("devbox") == null);
}

test "a list whose save fails is the old one, but for a flush of the directory, which leaves the new one in place" {
    const gpa = testing.allocator;
    const effects = [_]sim_sys.Effect{ .fail, .fail_dropping };
    for (effects) |effect| {
        var sim: sim_sys.SimSys = .init(gpa, .{});
        defer sim.deinit();
        sim.mkdirDurable("/data");
        const ops = sim.ops();
        var reg: Registry = .init(gpa);
        defer reg.deinit();
        try reg.add(.{ .name = "devbox", .ssh_target = "h", .added_at_ns = 1 });
        try reg.saveWith(&ops, gpa, "/data");
        try reg.add(.{ .name = "mini", .ssh_target = "h", .added_at_ns = 2 });
        const calls = sim.calls;
        var unflushed: u32 = 0;
        var passed_over: u32 = 0;
        var at: u64 = 1;
        while (true) : (at += 1) {
            var tried = try sim.clone(gpa);
            defer tried.deinit();
            const tried_ops = tried.ops();
            tried.fault = .{ .at = calls + at, .effect = effect };
            const flushes = tried.op_calls.get(.flush_dir);
            const saved = reg.saveWith(&tried_ops, gpa, "/data");
            const holds_new = std.mem.indexOf(u8, tried.contents("/data/" ++ file_name).?, "mini") != null;
            if (tried.fault != null) {
                try saved;
                break;
            }
            if (saved) |_| {
                // The look for a file a stopped save left: the list does not wait for it.
                passed_over += 1;
                try testing.expect(holds_new);
            } else |_| if (tried.op_calls.get(.flush_dir) > flushes) {
                unflushed += 1;
                try testing.expectError(error.NotFlushed, saved);
                try testing.expect(holds_new);
                // The next save puts its name on the disk too.
                try reg.saveWith(&tried_ops, gpa, "/data");
                tried.crash();
                tried.restart();
                try testing.expect(std.mem.indexOf(u8, tried.contents("/data/" ++ file_name).?, "mini") != null);
            } else {
                try testing.expectError(error.WriteFailed, saved);
                try testing.expect(!holds_new);
            }
        }
        try testing.expectEqual(@as(u32, 1), unflushed);
        try testing.expectEqual(@as(u32, 1), passed_over);
    }
}

test "a host is added once, by a name and a target the list takes, and the list has a bound" {
    var reg: Registry = .init(testing.allocator);
    defer reg.deinit();
    try reg.add(.{ .name = "devbox", .ssh_target = "devbox", .added_at_ns = 1 });
    try testing.expectError(error.Duplicate, reg.add(.{ .name = "devbox", .ssh_target = "other", .added_at_ns = 2 }));
    try testing.expectError(error.Invalid, reg.add(.{ .name = "local", .ssh_target = "h", .added_at_ns = 2 }));
    try testing.expectError(error.Invalid, reg.add(.{ .name = "ok", .ssh_target = "-oProxyCommand=x", .added_at_ns = 2 }));
    try testing.expectError(error.Invalid, reg.add(.{ .name = "ok", .ssh_target = "h", .remote_data_dir = "/a; rm -rf /", .added_at_ns = 2 }));
    try testing.expectError(error.Invalid, reg.add(.{ .name = "ok", .ssh_target = "h", .os = "li nux", .added_at_ns = 2 }));
    var name_buf: [8]u8 = undefined;
    for (1..hosts_max) |i| {
        try reg.add(.{ .name = try std.fmt.bufPrint(&name_buf, "h{d}", .{i}), .ssh_target = "h", .added_at_ns = 3 });
    }
    try testing.expectError(error.Full, reg.add(.{ .name = "last", .ssh_target = "h", .added_at_ns = 4 }));
    // What a host says of itself is kept only as a plain word.
    try reg.seen("devbox", 9, "linux; id", null);
    try testing.expect(reg.find("devbox").?.os == null);
    try testing.expectEqual(@as(?i64, 9), reg.find("devbox").?.last_seen_ns);
}

test "a file that is no list, or names a host ssh would misread, is refused whole and left as it is" {
    var td = try testdir.make();
    defer td.remove();
    const dir = td.path();
    const damaged = [_][]const u8{
        "",
        "not json",
        "[]",
        "{\"v\":1}",
        "{\"v\":2,\"hosts\":[]}",
        "{\"v\":1,\"hosts\":[{\"name\":\"devbox\"}]}",
        "{\"v\":1,\"hosts\":[{\"name\":\"local\",\"ssh_target\":\"h\",\"added_at_ns\":1}]}",
        "{\"v\":1,\"hosts\":[{\"name\":\"devbox\",\"ssh_target\":\"-oProxyCommand=x\",\"added_at_ns\":1}]}",
        "{\"v\":1,\"hosts\":[{\"name\":\"devbox\",\"ssh_target\":\"h\",\"remote_data_dir\":\"/a b\",\"added_at_ns\":1}]}",
        "{\"v\":1,\"hosts\":[{\"name\":\"a\",\"ssh_target\":\"h\",\"added_at_ns\":1},{\"name\":\"a\",\"ssh_target\":\"i\",\"added_at_ns\":2}]}",
    };
    for (damaged) |text| {
        try sys.writeFileAtomic(dir, file_name, text);
        try testing.expectError(error.Damaged, Registry.load(testing.allocator, dir));
        var file_buf: sys.PathBuf = undefined;
        const kept = try sys.readFileAlloc(testing.allocator, try sys.pathZ(&file_buf, "{s}/{s}", .{ dir, file_name }), file_max);
        defer testing.allocator.free(kept);
        try testing.expectEqualStrings(text, kept);
    }
    // `read` gives those of its hosts that can be reached, and says that they are not all.
    try sys.writeFileAtomic(dir, file_name, "{\"v\":1,\"hosts\":[{\"name\":\"devbox\",\"ssh_target\":\"h\"},{\"name\":\"My Box\",\"ssh_target\":\"i\"},{\"name\":\"devbox\",\"ssh_target\":\"j\"},7]}");
    try testing.expectError(error.Damaged, Registry.load(testing.allocator, dir));
    {
        var some = try Registry.read(testing.allocator, dir);
        defer some.deinit();
        try testing.expect(!some.whole);
        try testing.expectEqual(@as(usize, 1), some.hosts.items.len);
        try testing.expectEqualStrings("h", some.hosts.items[0].ssh_target);
    }
    // A field this version does not know is passed over: a later version's file still reads.
    try sys.writeFileAtomic(dir, file_name, "{\"v\":1,\"later\":true,\"hosts\":[{\"name\":\"devbox\",\"ssh_target\":\"h\",\"remote_ravine_path\":\"/home/u/.local/bin/ravine\",\"added_at_ns\":1,\"color\":\"red\"}]}");
    var reg = try Registry.load(testing.allocator, dir);
    defer reg.deinit();
    try testing.expectEqualStrings("h", reg.find("devbox").?.ssh_target);
    try testing.expectEqualStrings("/home/u/.local/bin/ravine", reg.find("devbox").?.remote_ravine_path.?);
    // A hostile remote_ravine_path is refused whole like remote_data_dir.
    try sys.writeFileAtomic(dir, file_name, "{\"v\":1,\"hosts\":[{\"name\":\"devbox\",\"ssh_target\":\"h\",\"remote_ravine_path\":\"/a;id\",\"added_at_ns\":1}]}");
    try testing.expectError(error.Damaged, Registry.load(testing.allocator, dir));
}

test "the lock serializes concurrent load-modify-save writers so no added host is lost" {
    var td = try testdir.make();
    defer td.remove();
    const dir = td.path();
    const Worker = struct {
        data: []const u8,
        prefix: []const u8,
        failed: bool = false,

        fn run(self: *@This()) void {
            var name_buf: [16]u8 = undefined;
            for (0..8) |i| {
                const name = std.fmt.bufPrint(&name_buf, "{s}-{d}", .{ self.prefix, i }) catch {
                    self.failed = true;
                    return;
                };
                const lock = Lock.acquire(self.data) catch {
                    self.failed = true;
                    return;
                };
                defer lock.release();
                var reg = Registry.load(testing.allocator, self.data) catch {
                    self.failed = true;
                    return;
                };
                defer reg.deinit();
                reg.add(.{ .name = name, .ssh_target = "h", .added_at_ns = @intCast(i + 1) }) catch {
                    self.failed = true;
                    return;
                };
                reg.save(testing.allocator, self.data) catch {
                    self.failed = true;
                    return;
                };
            }
        }
    };
    var a: Worker = .{ .data = dir, .prefix = "alpha" };
    var b: Worker = .{ .data = dir, .prefix = "beta" };
    const t1 = try std.Thread.spawn(.{}, Worker.run, .{&a});
    const t2 = try std.Thread.spawn(.{}, Worker.run, .{&b});
    t1.join();
    t2.join();
    try testing.expect(!a.failed);
    try testing.expect(!b.failed);
    var final = try Registry.load(testing.allocator, dir);
    defer final.deinit();
    try testing.expectEqual(@as(usize, 16), final.hosts.items.len);
}

test "an engine that starts while the list is saved takes nothing from it, and a new file a stop left is taken by the next save" {
    var td = try testdir.make();
    defer td.remove();
    const EngineStarts = struct {
        /// What an engine does with the data directory once it holds its lock, as another process
        /// is about to rename its new list.
        fn rename(ctx: *anyopaque, from: [:0]const u8, to: [:0]const u8) sys.WriteError!void {
            var buf: sys.PathBuf = undefined;
            const dir = sys.pathZ(&buf, "{s}", .{std.fs.path.dirname(to).?}) catch return error.WriteFailed;
            sys.real.removeNewFiles(testing.allocator, dir) catch return error.WriteFailed;
            return sys.real.vtable.rename(ctx, from, to);
        }
        fn stopped(_: *anyopaque, _: [:0]const u8, _: [:0]const u8) sys.WriteError!void {
            return error.WriteFailed;
        }
        fn kept(_: *anyopaque, _: [:0]const u8) sys.WriteError!void {
            return error.WriteFailed;
        }
    };
    var vtable = sys.real.vtable.*;
    vtable.rename = EngineStarts.rename;
    const machine: sys.Sys = .{ .ctx = sys.real.ctx, .vtable = &vtable };
    var r: Registry = .init(testing.allocator);
    defer r.deinit();
    try r.add(.{ .name = "devbox", .ssh_target = "me@devbox", .added_at_ns = 1 });
    try r.saveWith(&machine, testing.allocator, td.path());

    // A command stopped between the two leaves its new file.
    vtable.rename = EngineStarts.stopped;
    const unlink = vtable.unlink;
    vtable.unlink = EngineStarts.kept;
    try testing.expectError(error.WriteFailed, r.saveWith(&machine, testing.allocator, td.path()));
    try testing.expectEqual(@as(usize, 2), try filesIn(td.path()));
    vtable.unlink = unlink;
    vtable.rename = EngineStarts.rename;
    try r.saveWith(&machine, testing.allocator, td.path());
    try testing.expectEqual(@as(usize, 1), try filesIn(td.path()));
}

fn filesIn(dir: [:0]const u8) !usize {
    const names = try sys.listDir(testing.allocator, dir);
    defer sys.freeNames(testing.allocator, names);
    return names.len;
}
