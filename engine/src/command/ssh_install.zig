//! `ravine ssh-install [--data <dir>] [--ssh-config <path>] [--uninstall]`: adds or removes
//! Ravine's two `Include` lines at the top of the user's SSH config, on the user's explicit
//! request (`computer-reached-over-ssh`): `Include "<data>/ssh/config"`, the entries of this
//! machine's computers, which its engine writes, then `Include "<data>/ssh/remote.conf"`, the
//! entries of the computers of the hosts the user registered, which `ravine host sync-ssh` writes
//! (`multi-host-fleet`). Installing makes the second file, with no entry, when it is not there,
//! so that the line names a file.
//!
//! Like `ravine proxy`, it is a host setup command, not an engine API action. It never rewrites a
//! symlink, a file owned by another user, or a file writable by others (`ssh/include.zig`).

const std = @import("std");
const io = @import("io");
const ssh = @import("ssh");
const calls = @import("calls.zig");
const parse = @import("parse.zig");
const table = @import("table.zig");

const sys = io.sys;
const default_data = io.default_data;
const Exit = table.Exit;
const World = calls.World;

/// Carries out `ravine ssh-install` (or `--uninstall`) and returns its exit code.
pub fn run(world: *const World, data_arg: ?[]const u8, args: parse.SshInstallArgs) u8 {
    var data_buf: sys.PathBuf = undefined;
    const data = data_arg orelse (default_data.defaultData(&data_buf, world.env, world.darwin) catch |err| switch (err) {
        error.NameTooLong => return fail(world, "the default data directory's path is too long: give --data.", .failed),
    }) orelse return fail(world, "no data directory: give --data, or set RAVINE_DATA or HOME.", .failed);

    var include_buf: sys.PathBuf = undefined;
    const include_path = sys.pathZ(&include_buf, "{s}/ssh/config", .{data}) catch {
        return fail(world, "the managed SSH config path is too long.", .failed);
    };
    var remote_buf: sys.PathBuf = undefined;
    const remote_path = sys.pathZ(&remote_buf, "{s}/ssh/{s}", .{ data, ssh.fleet.conf_name }) catch {
        return fail(world, "the managed SSH config path is too long.", .failed);
    };
    const include_paths = [_][]const u8{ include_path, remote_path };

    var dir_buf: sys.PathBuf = undefined;
    var ssh_dir: [:0]const u8 = undefined;
    var config_name: []const u8 = "config";
    if (args.ssh_config) |cfg| {
        const dir = std.fs.path.dirname(cfg) orelse {
            return fail(world, "--ssh-config must include a directory path.", .failed);
        };
        const base = std.fs.path.basename(cfg);
        if (base.len == 0) return fail(world, "--ssh-config must name a file.", .failed);
        ssh_dir = sys.pathZ(&dir_buf, "{s}", .{dir}) catch {
            return fail(world, "the SSH config directory path is too long.", .failed);
        };
        config_name = base;
    } else {
        const home = world.env.get("HOME") orelse {
            return fail(world, "HOME is not set: give --ssh-config.", .failed);
        };
        ssh_dir = sys.pathZ(&dir_buf, "{s}/.ssh", .{home}) catch {
            return fail(world, "the default SSH directory path is too long: give --ssh-config.", .failed);
        };
    }

    const changed = if (args.uninstall)
        ssh.include.uninstallAll(world.gpa, ssh_dir, config_name, &include_paths) catch |err| return failInclude(world, err)
    else
        ssh.include.installAll(world.gpa, ssh_dir, config_name, &include_paths, &.{}) catch |err| return failInclude(world, err);
    // The second line names a file from the first. ssh reads past an include of no file, so the
    // lines hold without it; a refused install makes nothing.
    if (!args.uninstall) ssh.fleet.ensureConf(data) catch |err| switch (err) {
        error.WriteFailed, error.NameTooLong => return fail(world, "the Include lines are in place, but ssh/remote.conf could not be made in the data directory, whose parent directory must be there. ravine host sync-ssh writes it.", .failed),
    };

    say: {
        if (args.uninstall) {
            if (changed) {
                world.out.print("Removed Include \"{s}\" and Include \"{s}\" from {s}/{s}.\n", .{ include_path, remote_path, ssh_dir, config_name }) catch break :say;
            } else {
                world.out.print("Include \"{s}\" and Include \"{s}\" were not present in {s}/{s}.\n", .{ include_path, remote_path, ssh_dir, config_name }) catch break :say;
            }
        } else {
            if (changed) {
                world.out.print("Installed Include \"{s}\" and Include \"{s}\" at the top of {s}/{s}.\n", .{ include_path, remote_path, ssh_dir, config_name }) catch break :say;
            } else {
                world.out.print("Include \"{s}\" and Include \"{s}\" are already first in {s}/{s}.\n", .{ include_path, remote_path, ssh_dir, config_name }) catch break :say;
            }
        }
        world.out.flush() catch break :say;
    }
    return 0;
}

fn failInclude(world: *const World, err: ssh.include.Error) u8 {
    return switch (err) {
        error.BadPath => fail(world, "the SSH config path or managed config path is not valid for OpenSSH.", .refused),
        error.NotRegular => fail(world, "refused to rewrite SSH config because it is a symlink or not a regular file.", .refused),
        error.NotYours => fail(world, "refused to rewrite SSH config because it is owned by another user.", .refused),
        error.WritableByOthers => fail(world, "refused to rewrite SSH config because group or others can write it.", .refused),
        error.TooLarge => fail(world, "refused to rewrite SSH config because it exceeds the size limit.", .refused),
        error.Busy => fail(world, "another Ravine process holds the SSH config lock.", .refused),
        error.AliasCollision => fail(world, "refused to rewrite SSH config because an existing Host block collides with a computer alias.", .refused),
        error.NameTooLong => fail(world, "the SSH config path is too long.", .failed),
        error.OutOfMemory => fail(world, "out of memory.", .failed),
        error.ReadFailed => fail(world, "could not read the SSH config file.", .failed),
        error.WriteFailed => fail(world, "could not write the SSH config file.", .failed),
    };
}

fn fail(world: *const World, message: []const u8, exit: Exit) u8 {
    say: {
        world.err.print("ravine ssh-install: {s}\n", .{message}) catch break :say;
        world.err.flush() catch break :say;
    }
    return @backingInt(exit);
}

const testing = std.testing;

fn makeTmpDir(buf: *sys.PathBuf) ![:0]const u8 {
    var rnd: [8]u8 = undefined;
    try sys.randomBytes(&rnd);
    const p = try sys.pathZ(buf, "/tmp/ravine-ssh-install-{x}", .{std.mem.readInt(u64, &rnd, .little)});
    try sys.mkdirPrivate(p);
    return p;
}

fn removeTree(dir: [:0]const u8) void {
    const names = sys.listDir(testing.allocator, dir) catch |err| switch (err) {
        error.NotFound, error.AccessDenied, error.OpenFailed, error.AlreadyExists, error.NameTooLong, error.OutOfMemory => return,
    };
    defer sys.freeNames(testing.allocator, names);
    for (names) |name| {
        var child_buf: sys.PathBuf = undefined;
        const child = sys.pathZ(&child_buf, "{s}/{s}", .{ dir, name }) catch |err| switch (err) {
            error.NameTooLong => continue,
        };
        const info = sys.stat(child) catch |err| switch (err) {
            error.NotFound, error.AccessDenied, error.OpenFailed, error.AlreadyExists, error.NameTooLong => {
                sys.unlink(child) catch |uerr| switch (uerr) {
                    error.WriteFailed => {},
                };
                continue;
            },
        };
        switch (info.kind) {
            .directory => removeTree(child),
            .file, .socket, .symlink, .other => sys.unlink(child) catch |uerr| switch (uerr) {
                error.WriteFailed => {},
            },
        }
    }
    sys.rmdir(dir) catch |err| switch (err) {
        error.WriteFailed => {},
    };
}

test "B12: ravine ssh-install installs Include first, is idempotent, and --uninstall removes it" {
    var root_buf: sys.PathBuf = undefined;
    const root_path = try makeTmpDir(&root_buf);
    defer removeTree(root_path);

    var data_buf: sys.PathBuf = undefined;
    const data_path = try sys.pathZ(&data_buf, "{s}/data", .{root_path});
    var cfg_buf: sys.PathBuf = undefined;
    const cfg_path = try sys.pathZ(&cfg_buf, "{s}/ssh/config", .{root_path});

    var out_buf: [1024]u8 = undefined;
    var err_buf: [1024]u8 = undefined;
    var out_w: std.Io.Writer = .fixed(&out_buf);
    var err_w: std.Io.Writer = .fixed(&err_buf);
    const env: default_data.TestEnv = .{ .pairs = &.{} };
    const world: World = .{ .gpa = testing.allocator, .out = &out_w, .err = &err_w, .env = env.env() };

    try testing.expectEqual(@as(u8, 0), run(&world, data_path, .{ .ssh_config = cfg_path }));
    try testing.expect(std.mem.indexOf(u8, out_w.buffered(), "Installed Include") != null);

    var want_buf: [1024]u8 = undefined;
    const want_line = try std.fmt.bufPrint(&want_buf, "Include \"{s}/ssh/config\"\nInclude \"{s}/ssh/remote.conf\"\n", .{ data_path, data_path });
    const content = try sys.readFileAlloc(testing.allocator, cfg_path, 4096);
    defer testing.allocator.free(content);
    try testing.expectEqualStrings(want_line, content);
    // The file of other machines' computers is made, with no entry, for its line to name.
    var remote_buf: sys.PathBuf = undefined;
    const remote_conf = try sys.readFileAlloc(testing.allocator, try sys.pathZ(&remote_buf, "{s}/ssh/remote.conf", .{data_path}), 4096);
    defer testing.allocator.free(remote_conf);
    try testing.expectEqualStrings(ssh.config.header, remote_conf);

    // Second run is idempotent.
    out_w = .fixed(&out_buf);
    try testing.expectEqual(@as(u8, 0), run(&world, data_path, .{ .ssh_config = cfg_path }));
    try testing.expect(std.mem.indexOf(u8, out_w.buffered(), "already first") != null);

    // Settings an older install left, with the first line alone, gain the second.
    {
        const fd = try sys.open(cfg_path, .write_create);
        defer sys.close(fd);
        var old_buf: [1024]u8 = undefined;
        try sys.writeAll(fd, try std.fmt.bufPrint(&old_buf, "Include \"{s}/ssh/config\"\nHost prod\n", .{data_path}));
    }
    out_w = .fixed(&out_buf);
    try testing.expectEqual(@as(u8, 0), run(&world, data_path, .{ .ssh_config = cfg_path }));
    try testing.expect(std.mem.indexOf(u8, out_w.buffered(), "Installed Include") != null);
    {
        const upgraded = try sys.readFileAlloc(testing.allocator, cfg_path, 4096);
        defer testing.allocator.free(upgraded);
        var upgraded_buf: [1024]u8 = undefined;
        try testing.expectEqualStrings(try std.fmt.bufPrint(&upgraded_buf, "{s}Host prod\n", .{want_line}), upgraded);
    }
    {
        const fd = try sys.open(cfg_path, .write_create);
        defer sys.close(fd);
        try sys.writeAll(fd, want_line);
    }

    // Uninstall removes only Ravine's lines.
    out_w = .fixed(&out_buf);
    try testing.expectEqual(@as(u8, 0), run(&world, data_path, .{ .ssh_config = cfg_path, .uninstall = true }));
    try testing.expect(std.mem.indexOf(u8, out_w.buffered(), "Removed Include") != null);
    const after = try sys.readFileAlloc(testing.allocator, cfg_path, 4096);
    defer testing.allocator.free(after);
    try testing.expectEqualStrings("", after);
}

test "B12: ravine ssh-install refuses symlinks without overwriting them" {
    var root_buf: sys.PathBuf = undefined;
    const root_path = try makeTmpDir(&root_buf);
    defer removeTree(root_path);

    var ssh_dir_buf: sys.PathBuf = undefined;
    const ssh_dir = try sys.pathZ(&ssh_dir_buf, "{s}/ssh", .{root_path});
    try sys.mkdirPrivate(ssh_dir);
    try sys.writeFileAtomic(ssh_dir, "real_config", "Host prod\n");
    var real_buf: sys.PathBuf = undefined;
    const real_cfg = try sys.pathZ(&real_buf, "{s}/real_config", .{ssh_dir});
    var link_buf: sys.PathBuf = undefined;
    const link_cfg = try sys.pathZ(&link_buf, "{s}/config", .{ssh_dir});
    try testing.expectEqual(@as(c_int, 0), std.c.symlink(real_cfg.ptr, link_cfg.ptr));

    var data_buf: sys.PathBuf = undefined;
    const data_path = try sys.pathZ(&data_buf, "{s}/data", .{root_path});

    var out_buf: [512]u8 = undefined;
    var err_buf: [512]u8 = undefined;
    var out_w: std.Io.Writer = .fixed(&out_buf);
    var err_w: std.Io.Writer = .fixed(&err_buf);
    const env: default_data.TestEnv = .{ .pairs = &.{} };
    const world: World = .{ .gpa = testing.allocator, .out = &out_w, .err = &err_w, .env = env.env() };

    try testing.expectEqual(@as(u8, 1), run(&world, data_path, .{ .ssh_config = link_cfg }));
    try testing.expect(std.mem.indexOf(u8, err_w.buffered(), "symlink") != null);
}
