//! What a Linux host must have before the helper driver runs a computer on it
//! (`linux-server-host`, `fork-shares-disk-blocks-v3`): `/dev/kvm`, which the engine's user can
//! open, and a data directory whose file system shares blocks between a computer's disk and its
//! forks. `check` is asked once, before the engine starts. What it finds missing has a name of
//! its own and the words that put it right: the engine says both and does not start, rather than
//! boot no computer later or copy a whole disk at every fork.
//!
//! `scopes` asks what a host may have and need not: a systemd of the user's that gives each
//! helper a scope of its own, in which it outlives the engine (`helper_daemon.systemd`). A host
//! without one still runs computers: each helper is then the engine's child and ends with it.

const std = @import("std");
const io = @import("io");
const storage = @import("storage");
const helper_daemon = @import("helper_daemon");

const sys = io.sys;
const c = std.c;
const systemd = helper_daemon.systemd;
const spawn = helper_daemon.spawn;

/// What a host lacks.
pub const Problem = enum {
    /// No `/dev/kvm`: the machine gives programs no hardware virtualization.
    kvm_unavailable,
    /// `/dev/kvm` is there, and the engine's user cannot open it.
    kvm_not_permitted,
    /// The data directory's file system shares no blocks: ext4, or an XFS made without reflink.
    store_shares_no_blocks,
    /// The data directory is there, and the question could not be asked of it.
    store_not_checked,
    /// The volume the data directory is on is full.
    store_full,

    /// The failure's name, as the engine says it when it does not start.
    pub fn name(p: Problem) []const u8 {
        return @tagName(p);
    }

    /// What puts it right, for the person who started the engine.
    pub fn remedy(p: Problem) []const u8 {
        return switch (p) {
            .kvm_unavailable => "computers on Linux need KVM: run the engine on a workstation, a dedicated or bare-metal server, or a cloud virtual machine with nested virtualization turned on, and load its module (sudo modprobe kvm_intel, or kvm_amd)",
            .kvm_not_permitted => "let the engine's user open it, then log in again: sudo usermod -aG kvm \"$USER\"",
            .store_shares_no_blocks => "keep the data directory on XFS (made with reflink) or Btrfs; on an ext4 drive, make an XFS store for it once, as root, of the size you choose: sudo engine/scripts/linux-setup-xfs-store.sh init <data directory> 64G",
            .store_not_checked => "check that the data directory belongs to the engine's user, who can write in it",
            .store_full => "free space on the volume the data directory is on, then start the engine again",
        };
    }
};

/// What `check` asks, so that a test can stand in for the machine.
pub const Host = struct {
    kvm_path: [:0]const u8 = "/dev/kvm",
    probe: *const fn (dir: []const u8) storage.io.ProbeError!void = storage.io.probeReflink,
};

/// The first thing this host lacks to run computers from `data_dir`, or null when it has all of
/// it. The data directory is made when it is not there, as the engine would make it: a file
/// system is asked of a directory it holds. One that cannot be made is left to the engine, which
/// names why when it starts.
pub fn check(data_dir: [:0]const u8, host: Host) ?Problem {
    const kvm = c.open(host.kvm_path.ptr, .{ .ACCMODE = .RDWR, .CLOEXEC = true }, @as(c.mode_t, 0));
    if (kvm < 0) return switch (c.errno(kvm)) {
        .NOENT, .NOTDIR, .NODEV, .NXIO => .kvm_unavailable,
        else => .kvm_not_permitted,
    };
    sys.close(kvm);
    sys.mkdirPrivate(data_dir) catch |err| switch (err) {
        error.WriteFailed => return null,
    };
    host.probe(data_dir) catch |err| switch (err) {
        error.Unsupported => return .store_shares_no_blocks,
        error.Failed => return .store_not_checked,
        error.NoSpace => return .store_full,
    };
    return null;
}

/// How `scopes` asks the user's systemd, so that a test can stand in for it.
pub const Manager = struct {
    /// `systemd-run`, by its full path.
    systemd_run: []const u8 = systemd.systemd_run,
    /// Where it finds the user's systemd (`runtimeDir`).
    runtime_dir: []const u8,
};

/// Where the programs of systemd find the user's: the engine's own `XDG_RUNTIME_DIR` when it
/// names a directory, else the one systemd keeps for user `uid`.
pub const runtimeDir = systemd.runtimeDir;

/// Whether the user's systemd gives this user a scope: asked by running, in a scope of no name,
/// a program that ends at once. It does not on a host without systemd, in most containers, and
/// for a user with no session and no lingering.
pub fn scopes(m: Manager) bool {
    var path_buf: sys.PathBuf = undefined;
    const path = sys.pathZ(&path_buf, "{s}", .{m.systemd_run}) catch |err| switch (err) {
        error.NameTooLong => return false,
    };
    var entry_buf: [sys.path_max + 32]u8 = undefined;
    const entry = std.fmt.bufPrintSentinel(&entry_buf, "{s}={s}", .{ systemd.runtime_dir_var, m.runtime_dir }, 0) catch |err| switch (err) {
        error.NoSpaceLeft => return false,
    };
    var argv: [systemd.probe_argv.len:null]?[*:0]const u8 = @splat(null);
    argv[0] = path.ptr;
    for (systemd.probe_argv[1..], argv[1..]) |arg, *slot| slot.* = arg.ptr;
    var env: [spawn.clean_env.len + 1:null]?[*:0]const u8 = @splat(null);
    for (spawn.clean_env, env[0..spawn.clean_env.len]) |e, *slot| slot.* = e;
    env[spawn.clean_env.len] = entry.ptr;
    const pid = spawn.spawn(.{ .path = path.ptr, .argv = &argv, .env = &env }) catch |err| switch (err) {
        error.Unsupported, error.SpawnFailed, error.NotFound, error.BadSpec => return false,
    };
    const ended = spawn.wait(pid) catch |err| switch (err) {
        error.WaitFailed => return false,
    };
    return switch (ended) {
        .code => |code| code == 0,
        .signal => false,
    };
}

const testing = std.testing;

/// Makes `{dir}/systemd-run` a program that writes where it was told the user's systemd is and
/// its arguments to `{dir}/asked`, and ends with `code`.
fn fakeSystemdRun(dir: [:0]const u8, out: *sys.PathBuf, code: u8) ![:0]const u8 {
    var text_buf: [2 * sys.path_max]u8 = undefined;
    const text = try std.fmt.bufPrint(&text_buf, "#!/bin/sh\necho \"$XDG_RUNTIME_DIR $*\" > '{s}/asked'\nexit {d}\n", .{ dir, code });
    return io.remote.writeTestExecutable(dir, "systemd-run", text, 0o700, out);
}

test "a host gives scopes exactly when systemd-run makes one for the user, asked where its systemd is" {
    var rnd: [8]u8 = undefined;
    try sys.randomBytes(&rnd);
    var dir_buf: sys.PathBuf = undefined;
    const dir = try sys.pathZ(&dir_buf, "/tmp/ravine-scopes-{x}", .{std.mem.readInt(u64, &rnd, .little)});
    try sys.mkdirPrivate(dir);
    defer sys.rmdir(dir) catch {};
    var asked_buf: sys.PathBuf = undefined;
    const asked = try sys.pathZ(&asked_buf, "{s}/asked", .{dir});
    defer sys.unlink(asked) catch {};
    var run_buf: sys.PathBuf = undefined;
    const program = try fakeSystemdRun(dir, &run_buf, 0);
    defer sys.unlink(program) catch {};

    // The scope was made: helpers get theirs.
    try testing.expect(scopes(.{ .systemd_run = program, .runtime_dir = "/run/user/4242" }));
    const said = try sys.readFileAlloc(testing.allocator, asked, 4096);
    defer testing.allocator.free(said);
    try testing.expectEqualStrings("/run/user/4242 --user --scope --quiet --collect -- /usr/bin/true\n", said);
    // systemd-run fails, as with no systemd of the user's to ask: none.
    _ = try fakeSystemdRun(dir, &run_buf, 1);
    try testing.expect(!scopes(.{ .systemd_run = program, .runtime_dir = "/run/user/4242" }));
    // No systemd-run at all: none.
    try testing.expect(!scopes(.{ .systemd_run = "/nowhere-at-all/systemd-run", .runtime_dir = "/run/user/4242" }));
}

fn shares(_: []const u8) storage.io.ProbeError!void {}

fn sharesNone(_: []const u8) storage.io.ProbeError!void {
    return error.Unsupported;
}

fn notAsked(_: []const u8) storage.io.ProbeError!void {
    return error.Failed;
}

fn hasNoRoom(_: []const u8) storage.io.ProbeError!void {
    return error.NoSpace;
}

test "a host with no KVM, one its user cannot open, or a store that shares no blocks is named, and one with all of it is not" {
    var rnd: [8]u8 = undefined;
    try sys.randomBytes(&rnd);
    var dir_buf: sys.PathBuf = undefined;
    const dir = try sys.pathZ(&dir_buf, "/tmp/ravine-host-{x}", .{std.mem.readInt(u64, &rnd, .little)});
    defer sys.rmdir(dir) catch {};
    // A device any user opens stands in for `/dev/kvm`.
    const open_device: [:0]const u8 = "/dev/null";

    // No KVM: said before anything is made on the disk.
    try testing.expectEqual(@as(?Problem, .kvm_unavailable), check(dir, .{ .kvm_path = "/nowhere-at-all/kvm", .probe = shares }));
    try testing.expectError(error.NotFound, sys.stat(dir));
    // A device this user cannot open for writing, unless the test runs as root, who opens all.
    if (sys.geteuid() != 0) {
        var locked_buf: sys.PathBuf = undefined;
        const locked = try sys.pathZ(&locked_buf, "{s}.kvm", .{dir});
        sys.close(try sys.open(locked, .create_exclusive));
        defer sys.unlink(locked) catch {};
        try sys.chmod(locked, 0o000);
        try testing.expectEqual(@as(?Problem, .kvm_not_permitted), check(dir, .{ .kvm_path = locked, .probe = shares }));
    }
    try testing.expectEqual(@as(?Problem, .store_shares_no_blocks), check(dir, .{ .kvm_path = open_device, .probe = sharesNone }));
    try testing.expectEqual(@as(?Problem, .store_not_checked), check(dir, .{ .kvm_path = open_device, .probe = notAsked }));
    // A full volume is named as one: who owns the directory has nothing to do with it.
    try testing.expectEqual(@as(?Problem, .store_full), check(dir, .{ .kvm_path = open_device, .probe = hasNoRoom }));
    try testing.expectEqual(@as(?Problem, null), check(dir, .{ .kvm_path = open_device, .probe = shares }));
    // The directory was made for the question, the engine's user's alone.
    const info = try sys.stat(dir);
    try testing.expectEqual(@as(u32, 0o700), info.mode);

    // The file system itself is asked: what it answers here depends on where the machine keeps
    // its temporary files, and is one of the two.
    const real = check(dir, .{ .kvm_path = open_device });
    try testing.expect(real == null or real.? == .store_shares_no_blocks);
    // A data directory that cannot be made is the engine's to name.
    try testing.expectEqual(@as(?Problem, null), check("/nowhere-at-all/ravine/data", .{ .kvm_path = open_device, .probe = sharesNone }));
}

test "every problem of a host has a name of its own and says what puts it right" {
    const problems = std.enums.values(Problem);
    for (problems, 0..) |p, i| {
        for (p.name()) |ch| try testing.expect(std.ascii.isLower(ch) or ch == '_');
        try testing.expect(p.remedy().len > 0);
        for (problems[0..i]) |other| try testing.expect(!std.mem.eql(u8, other.name(), p.name()));
    }
    try testing.expect(std.mem.indexOf(u8, Problem.store_shares_no_blocks.remedy(), "linux-setup-xfs-store.sh init") != null);
    try testing.expect(std.mem.indexOf(u8, Problem.kvm_not_permitted.remedy(), "kvm") != null);
    try testing.expect(std.mem.indexOf(u8, Problem.kvm_unavailable.remedy(), "nested virtualization") != null);
}
