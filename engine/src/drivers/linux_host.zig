//! What a Linux host must have before the helper driver runs a computer on it
//! (`linux-server-host`, `fork-shares-disk-blocks-v3`): `/dev/kvm`, which the engine's user can
//! open, and a data directory whose file system shares blocks between a computer's disk and its
//! forks. `check` is asked once, before the engine starts. What it finds missing has a name of
//! its own and the words that put it right: the engine says both and does not start, rather than
//! boot no computer later or copy a whole disk at every fork.

const std = @import("std");
const io = @import("io");
const storage = @import("storage");

const sys = io.sys;
const c = std.c;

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
    };
    return null;
}

const testing = std.testing;

fn shares(_: []const u8) storage.io.ProbeError!void {}

fn sharesNone(_: []const u8) storage.io.ProbeError!void {
    return error.Unsupported;
}

fn notAsked(_: []const u8) storage.io.ProbeError!void {
    return error.Failed;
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
