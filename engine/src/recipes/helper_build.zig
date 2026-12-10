//! The build computer of a recipe as `ravine-helper` runs one on a Mac (`nix-under-recipes`,
//! `computers-linux-main-on-a-mac`): the `builder.BuildRunner` the helper driver gives the
//! builder.
//!
//! A build computer is a computer the engine does not hold. It has a data directory of its
//! own, apart from the engine's, where `spawn`:
//!
//! 1. makes the folder of a computer with a new id, `{dir}/computers/c-<hex16>/`;
//! 2. moves the disk to build on into it, as its `disk.raw`;
//! 3. writes its lease: this one helper generation may run it, its network is limited to the
//!    hosts the launch names, and it attaches no secret;
//! 4. starts `ravine-helper run` for it, with an environment that holds a fixed `PATH` and
//!    nothing of the engine's, no descriptor of the engine's but the build's log, and its
//!    output in that log;
//! 5. asks the driver to put the build script in the computer and start it (`Deliver`).
//!
//! The script powers the computer off when it ends, and the helper ends with it. `poll` then
//! moves the disk back to where the builder checks it, and removes the folder. A helper that
//! is ended early leaves its folder removed, disk included.
//!
//! What it does not do is reach into the computer: that is the driver's, which holds the key
//! the base system's disk trusts.

const std = @import("std");
const io = @import("io");
const helper_daemon = @import("helper_daemon");
const builder = @import("builder.zig");
const store = @import("store.zig");

const c = std.c;
const sys = io.sys;
const lease = helper_daemon.lease;
const spawn = helper_daemon.spawn;

/// How the build script reaches the build computer.
pub const Deliver = struct {
    ctx: *anyopaque,
    /// Puts `launch.script` in build computer `computer`, whose helper was just started, and
    /// starts it as root. It returns once the script runs, and bounds its own wait for the
    /// computer to come up.
    start_fn: *const fn (ctx: *anyopaque, computer: u64, launch: *const builder.BuildLaunch) error{DeliverFailed}!void,

    pub fn start(d: Deliver, computer: u64, launch: *const builder.BuildLaunch) error{DeliverFailed}!void {
        return d.start_fn(d.ctx, computer, launch);
    }
};

pub const Config = struct {
    /// The data directory build computers live in: one of their own, never the engine's, so
    /// that no build computer is among the engine's computers. It is on the volume of the
    /// engine's data directory, and short enough that `{dir}/h/<16 hex>.sock` is a socket's
    /// path.
    build_data_dir: []const u8,
    /// `ravine-helper`, by its full path.
    helper_bin: []const u8,
    libkrun_path: []const u8 = "",
    gvproxy_path: []const u8 = "",
    kernel_path: []const u8 = "",
    deliver: Deliver,
};

/// The helper generation a build computer runs under: it is started once.
const generation: u64 = 1;

pub const HelperBuildRunner = struct {
    cfg: Config,
    pid: c.pid_t = -1,
    reaped: bool = true,
    status: builder.ChildStatus = .exited_failed,
    folder_buf: sys.PathBuf = undefined,
    folder_len: usize = 0,
    /// Where the builder looks for the built disk.
    home_buf: sys.PathBuf = undefined,
    home_len: usize = 0,

    pub fn runner(self: *HelperBuildRunner) builder.BuildRunner {
        return .{ .ctx = self, .spawn_fn = doSpawn };
    }

    fn folder(self: *const HelperBuildRunner) [:0]const u8 {
        return self.folder_buf[0..self.folder_len :0];
    }

    fn home(self: *const HelperBuildRunner) [:0]const u8 {
        return self.home_buf[0..self.home_len :0];
    }

    fn doSpawn(ctx: *anyopaque, launch: *const builder.BuildLaunch) builder.RunnerError!builder.BuildChild {
        const self: *HelperBuildRunner = @ptrCast(@alignCast(ctx));
        // One build at a time: the one before was waited for.
        if (!self.reaped) return error.RunnerFailed;

        // The lease: limited to the build's hosts, and no secret.
        const id = lease.newComputerId() catch return error.RunnerFailed;
        var held: lease.Lease = .{ .computer = id, .generation = generation, .run = true, .effect = 1 };
        held.policy.epoch = 1;
        held.policy.mode = .limited;
        for (launch.allow_hosts) |host| held.policy.hosts.add(host) catch return error.RunnerFailed;

        var data_buf: sys.PathBuf = undefined;
        const data = sys.pathZ(&data_buf, "{s}", .{self.cfg.build_data_dir}) catch return error.RunnerFailed;
        var computers_buf: sys.PathBuf = undefined;
        const computers = sys.pathZ(&computers_buf, "{s}/computers", .{data}) catch return error.RunnerFailed;
        var name_buf: [18]u8 = undefined;
        const dir = sys.pathZ(&self.folder_buf, "{s}/{s}", .{ computers, lease.folderName(&name_buf, id) }) catch return error.RunnerFailed;
        self.folder_len = dir.len;
        const back = sys.pathZ(&self.home_buf, "{s}", .{launch.disk_path}) catch return error.RunnerFailed;
        self.home_len = back.len;
        var disk_buf: sys.PathBuf = undefined;
        const disk = sys.pathZ(&disk_buf, "{s}/{s}", .{ dir, store.disk_file }) catch return error.RunnerFailed;

        sys.mkdirPrivate(data) catch return error.RunnerFailed;
        sys.mkdirPrivate(computers) catch return error.RunnerFailed;
        sys.mkdirExclusive(dir) catch return error.RunnerFailed;
        errdefer removeFolder(dir);
        lease.write(dir, &held) catch return error.RunnerFailed;
        sys.rename(launch.disk_path, disk) catch return error.RunnerFailed;
        // A start that fails leaves the disk where the builder removes it.
        errdefer sys.rename(disk, back) catch |err| switch (err) {
            error.WriteFailed => {},
        };

        const pid = self.start(id, data, launch) catch return error.RunnerFailed;
        self.pid = pid;
        self.reaped = false;
        self.status = .running;
        self.cfg.deliver.start(id, launch) catch |err| switch (err) {
            error.DeliverFailed => {
                self.end();
                return error.RunnerFailed;
            },
        };
        return .{ .ctx = self, .poll_fn = doPoll, .kill_and_wait_fn = doKillAndWait };
    }

    /// Starts `ravine-helper run` for computer `id` of the build's data directory.
    fn start(self: *HelperBuildRunner, id: u64, data: [:0]const u8, launch: *const builder.BuildLaunch) error{StartFailed}!c.pid_t {
        var hex: [16]u8 = undefined;
        lease.hex16(&hex, id);
        var generation_buf: [20]u8 = undefined;
        const generation_text = std.fmt.bufPrint(&generation_buf, "{d}", .{generation}) catch return error.StartFailed;
        var cpus_buf: [4]u8 = undefined;
        const cpus_text = std.fmt.bufPrint(&cpus_buf, "{d}", .{launch.cpus}) catch return error.StartFailed;
        var mem_buf: [12]u8 = undefined;
        const mem_text = std.fmt.bufPrint(&mem_buf, "{d}", .{launch.mem_mib}) catch return error.StartFailed;

        var args: Args = .{};
        for ([_][]const u8{ self.cfg.helper_bin, "run", "--computer", &hex, "--data", data, "--generation", generation_text, "--cpus", cpus_text, "--mem", mem_text }) |arg| try args.add(arg);
        for ([_][2][]const u8{
            .{ "--libkrun", self.cfg.libkrun_path },
            .{ "--gvproxy", self.cfg.gvproxy_path },
            .{ "--kernel", self.cfg.kernel_path },
        }) |pair| {
            if (pair[1].len == 0) continue;
            try args.add(pair[0]);
            try args.add(pair[1]);
        }

        const log_fd = sys.open(launch.log_path, .write_create) catch return error.StartFailed;
        defer sys.close(log_fd);
        const keep = [_]spawn.Keep{
            .{ .from = log_fd, .to = c.STDOUT_FILENO },
            .{ .from = log_fd, .to = c.STDERR_FILENO },
        };
        const prog = args.ptrs[0] orelse return error.StartFailed;
        return spawn.spawn(.{
            .path = prog,
            .argv = args.ptrs[0..args.count :null].ptr,
            // A fixed `PATH` and a locale: nothing the engine was given reaches the helper.
            .env = &spawn.clean_env,
            .keep = &keep,
        }) catch return error.StartFailed;
    }

    fn doPoll(ctx: *anyopaque) builder.ChildStatus {
        const self: *HelperBuildRunner = @ptrCast(@alignCast(ctx));
        if (self.reaped) return self.status;
        const exit = spawn.reap(self.pid) catch {
            // A helper that cannot be waited for is not one whose disk is kept.
            self.end();
            return self.status;
        };
        const ended = exit orelse return .running;
        self.reaped = true;
        const clean = switch (ended) {
            .code => |code| code == 0,
            .signal => false,
        };
        self.status = if (clean and self.returnDisk()) .exited_ok else .exited_failed;
        removeFolder(self.folder());
        return self.status;
    }

    /// Moves the built disk back to where the builder checks it.
    fn returnDisk(self: *HelperBuildRunner) bool {
        var disk_buf: sys.PathBuf = undefined;
        const disk = sys.pathZ(&disk_buf, "{s}/{s}", .{ self.folder(), store.disk_file }) catch return false;
        sys.rename(disk, self.home()) catch return false;
        return true;
    }

    fn doKillAndWait(ctx: *anyopaque) void {
        const self: *HelperBuildRunner = @ptrCast(@alignCast(ctx));
        self.end();
    }

    /// Ends the helper and removes its folder, the disk in it too: a build that is ended
    /// keeps nothing.
    fn end(self: *HelperBuildRunner) void {
        if (!self.reaped and self.pid > 0) {
            _ = c.kill(self.pid, c.SIG.KILL);
            _ = spawn.wait(self.pid) catch |err| switch (err) {
                // Nothing more can be done for a child that cannot be waited for.
                error.WaitFailed => {},
            };
        }
        self.reaped = true;
        self.status = .exited_failed;
        removeFolder(self.folder());
    }
};

/// The arguments of one start, each ended by a zero byte, in one buffer.
const Args = struct {
    ptrs: [24]?[*:0]const u8 = @splat(null),
    count: usize = 0,
    text: [4 * sys.path_max]u8 = undefined,
    used: usize = 0,

    fn add(a: *Args, arg: []const u8) error{StartFailed}!void {
        // The last pointer stays null: it ends the list.
        if (a.count + 1 >= a.ptrs.len or a.used + arg.len + 1 > a.text.len) return error.StartFailed;
        if (std.mem.indexOfScalar(u8, arg, 0) != null) return error.StartFailed;
        @memcpy(a.text[a.used..][0..arg.len], arg);
        a.text[a.used + arg.len] = 0;
        a.ptrs[a.count] = a.text[a.used .. a.used + arg.len :0].ptr;
        a.used += arg.len + 1;
        a.count += 1;
    }
};

/// Removes a build computer's folder and what the helper left in it, one folder deep. What
/// cannot be removed stays in the build's own data directory, where nothing reads it.
fn removeFolder(dir: [:0]const u8) void {
    removeTree(dir, 1);
}

fn removeTree(dir: [:0]const u8, depth: u8) void {
    const gpa = std.heap.page_allocator;
    const names = sys.listDir(gpa, dir) catch return;
    defer sys.freeNames(gpa, names);
    for (names) |name| {
        var buf: sys.PathBuf = undefined;
        const path = sys.pathZ(&buf, "{s}/{s}", .{ dir, name }) catch continue;
        const info = sys.stat(path) catch continue;
        switch (info.kind) {
            .directory => if (depth > 0) removeTree(path, depth - 1),
            .file, .socket, .symlink, .other => sys.unlink(path) catch |err| switch (err) {
                error.WriteFailed => {},
            },
        }
    }
    sys.rmdir(dir) catch |err| switch (err) {
        error.WriteFailed => {},
    };
}
