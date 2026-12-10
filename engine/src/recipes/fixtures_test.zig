//! What the tests of the recipes share: recipes written out, checksums, and a folder of the
//! real disk that is removed when its test ends. It holds no test of its own.

const std = @import("std");

/// `text` written `n` times.
pub fn repeat(comptime text: []const u8, comptime n: usize) *const [text.len * n]u8 {
    const made = comptime blk: {
        var out: [text.len * n]u8 = undefined;
        for (0..n) |i| @memcpy(out[i * text.len ..][0..text.len], text);
        break :blk out;
    };
    return &made;
}

pub const sha_a = repeat("a1", 32);
pub const sha_b = repeat("b2", 32);
pub const sha_c = repeat("c3", 32);

/// A recipe that names everything a recipe may: the one the task's scenarios start from.
pub const full =
    \\# A development computer.
    \\system = "ubuntu-26.04"
    \\
    \\[packages]
    \\node = "22"
    \\python = "3.13"
    \\postgres = "17"
    \\ripgrep = "latest"
    \\git = "latest"
    \\jq = "latest"
    \\
    \\[agents]
    \\
++ "claude-code = { version = \"2.1.345\", sha256_x86_64 = \"" ++ sha_a ++ "\", sha256_arm64 = \"" ++ sha_b ++ "\" }\n" ++
    "codex = { version = \"0.50.0\", sha256 = \"" ++ sha_c ++ "\" }\n" ++
    \\
    \\[computer]
    \\cpus = 4
    \\memory = "8G"
    \\disk = "20G"
    \\
    \\[rules]
    \\allow = ["api.anthropic.com", "github.com"]
    \\
    \\[secrets]
    \\require = ["GITHUB_TOKEN"]
    \\
;

/// The smallest recipe: a system and nothing added to it.
pub const bare = "system = \"ubuntu-26.04\"\n";

/// A recipe of packages alone.
pub const packages_only =
    \\system = "ubuntu-26.04"
    \\
    \\[packages]
    \\git = "latest"
    \\jq = "latest"
    \\
;

// ---------------------------------------------------------------------------------------------
// A folder of the machine's own disk
// ---------------------------------------------------------------------------------------------

const io = @import("io");
const sys = io.sys;

/// A new folder under `$ATELIER_TMP`, or `/tmp` without one, removed with all it holds when
/// its test ends.
pub const TmpDir = struct {
    buf: sys.PathBuf = undefined,
    len: usize = 0,

    pub fn init() !TmpDir {
        var t: TmpDir = .{};
        var rnd: [8]u8 = undefined;
        try sys.randomBytes(&rnd);
        const root = sys.getenv("ATELIER_TMP") orelse "/tmp";
        const dir = try sys.pathZ(&t.buf, "{s}/ravine-recipes-{x}", .{ root, std.mem.readInt(u64, &rnd, .little) });
        t.len = dir.len;
        try sys.mkdirExclusive(dir);
        return t;
    }

    pub fn path(t: *const TmpDir) [:0]const u8 {
        return t.buf[0..t.len :0];
    }

    pub fn deinit(t: *TmpDir) void {
        removeTree(t.path(), 8);
    }
};

pub fn removeTree(dir: [:0]const u8, depth: u8) void {
    const gpa = std.testing.allocator;
    const names = sys.listDir(gpa, dir) catch return;
    defer sys.freeNames(gpa, names);
    for (names) |name| {
        var buf: sys.PathBuf = undefined;
        const child = sys.pathZ(&buf, "{s}/{s}", .{ dir, name }) catch continue;
        const info = sys.stat(child) catch continue;
        switch (info.kind) {
            .directory => if (depth > 0) removeTree(child, depth - 1),
            .file, .socket, .symlink, .other => sys.unlink(child) catch |err| switch (err) {
                // What a test's folder keeps is left to whoever clears the temporary folder.
                error.WriteFailed => {},
            },
        }
    }
    sys.rmdir(dir) catch |err| switch (err) {
        error.WriteFailed => {},
    };
}

/// Writes `bytes` as the whole file at `path`.
pub fn writeFile(path: [:0]const u8, bytes: []const u8) !void {
    const fd = try sys.open(path, .write_create);
    defer sys.close(fd);
    try sys.writeAll(fd, bytes);
}

/// The whole file at `path`, in memory the caller frees.
pub fn readFile(path: [:0]const u8) ![]u8 {
    return sys.readFileAlloc(std.testing.allocator, path, 64 * 1024 * 1024);
}

pub fn exists(path: [:0]const u8) bool {
    _ = sys.stat(path) catch return false;
    return true;
}
