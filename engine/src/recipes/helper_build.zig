//! The build computer of a recipe as `ravine-helper` runs one on a Mac (`nix-under-recipes`,
//! `computers-linux-main-on-a-mac`): the `builder.BuildRunner` the builder is given.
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
//! 5. puts the build script in the computer and starts it (`Deliver`).
//!
//! The script powers the computer off when it ends, and the helper ends with it. `poll` then
//! moves the disk back to where the builder checks it, and removes the folder. A helper that
//! is ended early leaves its folder removed, disk included.
//!
//! **How the script reaches the computer.** `SshDeliver` is the `Deliver` of a real build: it
//! runs `ssh` as the base system's user, with the key kept beside the base system's disk, over
//! the connection the computer's own helper gives (`ravine proxy-vm`, no port and no network),
//! and holds the computer to the base system's host key. The session forwards nothing, asks
//! nothing, reads no settings of the user's, and gets none of the caller's environment. It
//! only starts the script: whether the build worked is read from the disk afterwards
//! (`builder.checkDisk`), never from what the computer says. A test gives a `Deliver` of its
//! own, so no test needs a computer.

const std = @import("std");
const io = @import("io");
const helper_daemon = @import("helper_daemon");
const ssh = @import("ssh");
const builder = @import("builder.zig");
const store = @import("store.zig");

const c = std.c;
const sys = io.sys;
const socket = io.socket;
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

        // Appended to, as the delivery's own lines are: neither writes over the other's.
        const log_fd = sys.open(launch.log_path, .append_create) catch return error.StartFailed;
        defer sys.close(log_fd);
        const keep = [_]spawn.Keep{
            .{ .from = log_fd, .to = c.STDOUT_FILENO },
            .{ .from = log_fd, .to = c.STDERR_FILENO },
        };
        const prog = args.ptrs[0] orelse return error.StartFailed;
        return spawn.spawn(.{
            .path = prog,
            .argv = args.list(),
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

// ---------------------------------------------------------------------------------------------
// The script sent over SSH
// ---------------------------------------------------------------------------------------------

/// What the build computer runs with the script on its standard input, as root: it keeps the
/// script in `/run`, which is memory, and starts it as a unit of its own. The build then goes
/// on once the session ends, and what it prints reaches the console, which the helper writes
/// to the build's log.
pub const start_command = "sudo -n /bin/sh -c 'umask 077; cat > /run/ravine-recipe-build.sh && " ++
    "systemd-run --quiet --unit=ravine-recipe-build --property=StandardOutput=journal+console " ++
    "--property=StandardError=journal+console /bin/sh /run/ravine-recipe-build.sh'";

/// What asks whether the build computer's SSH server answers.
pub const probe_command = "true";

/// The stage a build fails at when its script does not reach the computer.
pub const stage = "deliver";

/// The key the base system's disk lets in, and the base system's host key: both beside its disk.
pub const identity_file = "id_ed25519";
pub const host_key_file = "ssh_host_ed25519_key.pub";
/// The user of the base system the script is sent as.
pub const guest_user = "ravine";

/// One `ssh` to a build computer.
pub const SshSession = struct {
    ssh_path: []const u8,
    /// A `known_hosts` that holds the base system's host key for `ravine-<computer>`, and no
    /// other line.
    known_hosts: []const u8,
    identity: []const u8,
    /// The `ravine` whose `proxy-vm` carries the connection, by its full path.
    ravine_bin: []const u8,
    build_data_dir: []const u8,
    computer: u64,
    connect_timeout_s: u16 = 5,

    /// The whole command line that runs `command` in the computer. A path an option holds
    /// between quotes is one ssh and a shell read as itself (`ssh.names.validPath`): any other
    /// gives no command line.
    pub fn arguments(t: *const SshSession, args: *Args, command: []const u8) error{StartFailed}!void {
        for ([_][]const u8{ t.ssh_path, t.known_hosts, t.identity, t.ravine_bin, t.build_data_dir }) |path| {
            if (!ssh.names.validPath(path)) return error.StartFailed;
        }
        var known_buf: [ssh.names.path_max + 32]u8 = undefined;
        const known = std.fmt.bufPrint(&known_buf, "UserKnownHostsFile=\"{s}\"", .{t.known_hosts}) catch return error.StartFailed;
        var proxy_buf: [2 * ssh.names.path_max + 64]u8 = undefined;
        const proxy = std.fmt.bufPrint(&proxy_buf, "ProxyCommand=\"{s}\" proxy-vm {d} --data \"{s}\"", .{ t.ravine_bin, t.computer, t.build_data_dir }) catch return error.StartFailed;
        var timeout_buf: [32]u8 = undefined;
        const timeout = std.fmt.bufPrint(&timeout_buf, "ConnectTimeout={d}", .{t.connect_timeout_s}) catch return error.StartFailed;
        var alias_buf: [32]u8 = undefined;
        const alias = std.fmt.bufPrint(&alias_buf, "ravine-{d}", .{t.computer}) catch return error.StartFailed;

        args.* = .{};
        // No settings of the user's or of the machine's, and no terminal.
        for ([_][]const u8{ t.ssh_path, "-F", "/dev/null", "-T" }) |arg| try args.add(arg);
        for ([_][]const u8{
            // Nothing is asked of a person, and no key is offered but the base system's.
            "BatchMode=yes",
            "IdentitiesOnly=yes",
            "IdentityAgent=none",
            // The computer is the base system or it is not reached: its host key is the one
            // pinned, and no other is learnt.
            "StrictHostKeyChecking=yes",
            "GlobalKnownHostsFile=/dev/null",
            "UpdateHostKeys=no",
            known,
            // Nothing is forwarded either way.
            "ForwardAgent=no",
            "ClearAllForwardings=yes",
            timeout,
            "LogLevel=ERROR",
            // The connection is the one the computer's own helper gives: no port, no network.
            proxy,
        }) |option| {
            try args.add("-o");
            try args.add(option);
        }
        for ([_][]const u8{ "-i", t.identity, "-l", guest_user, alias, command }) |arg| try args.add(arg);
    }
};

/// The `Deliver` of a real build: the script sent to the build computer over SSH.
///
/// It pins the base system's host key for the computer, waits for the computer's SSH server to
/// answer, and hands the script to `start_command`. It returns once that command ended well,
/// which is once the script runs. What goes wrong is said in the build's log, as the stage
/// `deliver`, with what ssh said of it.
pub const SshDeliver = struct {
    /// Where the build computer lives: the runner's `Config.build_data_dir`.
    build_data_dir: []const u8,
    /// The folder that holds the base system's disk, with its login key and its host key.
    base_dir: []const u8,
    /// The `ravine` whose `proxy-vm` carries the connection, by its full path.
    ravine_bin: []const u8,
    ssh_path: []const u8 = io.remote.ssh_default,
    /// How long the computer is given to answer on SSH once its helper started.
    boot_wait_ms: u32 = 90_000,
    /// How long one ssh may take: a try to reach the computer, or the session that starts the
    /// script.
    session_timeout_ms: u32 = 30_000,
    poll_ms: u32 = 250,
    stopping: ?*const std.atomic.Value(bool) = null,

    pub fn deliver(self: *SshDeliver) Deliver {
        return .{ .ctx = self, .start_fn = start };
    }

    const Failure = error{
        BadPath,
        NoIdentity,
        NoHostKey,
        PinFailed,
        NoAnswer,
        Stopped,
        NotStarted,
    };

    fn start(ctx: *anyopaque, computer: u64, launch: *const builder.BuildLaunch) error{DeliverFailed}!void {
        const self: *SshDeliver = @ptrCast(@alignCast(ctx));
        // The build's log is where a failed build is read: what ssh says goes there too.
        const log: ?sys.Fd = sys.open(launch.log_path, .append_create) catch null;
        defer if (log) |fd| sys.close(fd);
        self.send(computer, launch, log) catch |err| {
            switch (err) {
                error.BadPath => say(log, "a path of this build is not one ssh takes between quotes", .{}),
                error.NoIdentity => say(log, "the base system's login key is not beside its disk", .{}),
                error.NoHostKey => say(log, "the base system's host key is not beside its disk, or is not one ssh-ed25519 key", .{}),
                error.PinFailed => say(log, "the build computer's known_hosts could not be written", .{}),
                error.NoAnswer => say(log, "the build computer did not answer on SSH within {d} s", .{self.boot_wait_ms / 1000}),
                error.Stopped => say(log, "the build was called off", .{}),
                error.NotStarted => say(log, "the build script could not be started in the build computer", .{}),
            }
            return error.DeliverFailed;
        };
    }

    fn stopped(self: *const SshDeliver) bool {
        const flag = self.stopping orelse return false;
        return flag.load(.acquire);
    }

    fn send(self: *const SshDeliver, computer: u64, launch: *const builder.BuildLaunch, log: ?sys.Fd) Failure!void {
        var beside_buf: sys.PathBuf = undefined;
        const beside = sys.pathZ(&beside_buf, "{s}", .{self.base_dir}) catch return error.BadPath;
        var real_buf: sys.PathBuf = undefined;
        const base = sys.realpath(beside, &real_buf) catch return error.NoIdentity;
        var identity_buf: sys.PathBuf = undefined;
        const identity = sys.pathZ(&identity_buf, "{s}/{s}", .{ base, identity_file }) catch return error.BadPath;
        if (!store.nonEmptyFile(&sys.real, identity)) return error.NoIdentity;

        // The base system's host key, for this computer and no other.
        var host_key_buf: sys.PathBuf = undefined;
        const host_key = sys.pathZ(&host_key_buf, "{s}/{s}", .{ base, host_key_file }) catch return error.BadPath;
        var line_buf: [ssh.hostkey.line_max_len + 64]u8 = undefined;
        const pin = blk: {
            const gpa = std.heap.page_allocator;
            const text = sys.readFileAlloc(gpa, host_key, 4096) catch return error.NoHostKey;
            defer gpa.free(text);
            break :blk ssh.hostkey.knownHostsLineOfPublicKey(&line_buf, computer, text) orelse return error.NoHostKey;
        };
        var name_buf: [18]u8 = undefined;
        var ssh_dir_buf: sys.PathBuf = undefined;
        const ssh_dir = sys.pathZ(&ssh_dir_buf, "{s}/computers/{s}/ssh", .{ self.build_data_dir, lease.folderName(&name_buf, computer) }) catch return error.BadPath;
        sys.mkdirPrivate(ssh_dir) catch return error.PinFailed;
        sys.writeFileAtomic(ssh_dir, "known_hosts", pin) catch return error.PinFailed;
        var known_buf: sys.PathBuf = undefined;
        const known_hosts = sys.pathZ(&known_buf, "{s}/known_hosts", .{ssh_dir}) catch return error.BadPath;

        const session: SshSession = .{
            .ssh_path = self.ssh_path,
            .known_hosts = known_hosts,
            .identity = identity,
            .ravine_bin = self.ravine_bin,
            .build_data_dir = self.build_data_dir,
            .computer = computer,
        };
        var args: Args = .{};
        session.arguments(&args, probe_command) catch return error.BadPath;
        const begun = sys.tryAwakeNs() catch return error.NoAnswer;
        while (true) {
            if (self.stopped()) return error.Stopped;
            if (self.run(&args, "", null)) break;
            const now = sys.tryAwakeNs() catch return error.NoAnswer;
            if (now - begun >= @as(u64, self.boot_wait_ms) * std.time.ns_per_ms) {
                // Once more, with what ssh says of it in the log.
                if (self.run(&args, "", log)) break;
                return error.NoAnswer;
            }
            sys.sleepMs(@max(self.poll_ms, 1));
        }
        if (self.stopped()) return error.Stopped;
        session.arguments(&args, start_command) catch return error.BadPath;
        if (!self.run(&args, launch.script, log)) return error.NotStarted;
    }

    /// Runs one ssh with `input` as its standard input, and what it prints in `out` when one is
    /// given, else nowhere. True when it took all of `input` and ended with 0 in its time. It
    /// gets a fixed `PATH` and nothing of this process's environment, and no descriptor but
    /// these.
    fn run(self: *const SshDeliver, args: *const Args, input: []const u8, out: ?sys.Fd) bool {
        var ends: [2]sys.Fd = undefined;
        if (c.socketpair(c.AF.UNIX, c.SOCK.STREAM, 0, &ends) != 0) return false;
        // Neither end is kept by a program another thread starts meanwhile.
        for (ends) |end| _ = c.fcntl(end, c.F.SETFD, @as(c_int, c.FD_CLOEXEC));
        if (sys.is_darwin) {
            // A write to an ssh that ended is an error to read, not a signal.
            const one: c_int = 1;
            _ = c.setsockopt(ends[0], c.SOL.SOCKET, c.SO.NOSIGPIPE, &one, @sizeOf(c_int));
        }
        var keep: [3]spawn.Keep = undefined;
        keep[0] = .{ .from = ends[1], .to = c.STDIN_FILENO };
        var kept: usize = 1;
        if (out) |fd| {
            keep[1] = .{ .from = fd, .to = c.STDOUT_FILENO };
            keep[2] = .{ .from = fd, .to = c.STDERR_FILENO };
            kept = 3;
        }
        const pid = start: {
            const prog = args.ptrs[0] orelse break :start null;
            break :start spawn.spawn(.{ .path = prog, .argv = args.list(), .env = &spawn.clean_env, .keep = keep[0..kept] }) catch null;
        } orelse {
            sys.close(ends[0]);
            sys.close(ends[1]);
            return false;
        };
        sys.close(ends[1]);
        socket.setTimeouts(ends[0], self.session_timeout_ms);
        const sent = if (socket.sendAll(ends[0], input)) |_| true else |err| switch (err) {
            error.SendFailed => false,
        };
        // The end of the script: `cat` in the computer ends, and the script is started.
        _ = c.shutdown(ends[0], c.SHUT.WR);
        sys.close(ends[0]);
        const code = self.ended(pid) orelse return false;
        return sent and code == 0;
    }

    /// Waits for the ssh `pid` and gives its exit code; null when a signal ended it, or it was
    /// ended here because it outlasted its time or the build was called off.
    fn ended(self: *const SshDeliver, pid: c.pid_t) ?u8 {
        const begun: ?u64 = sys.tryAwakeNs() catch null;
        while (true) {
            const exit = spawn.reap(pid) catch return null;
            if (exit) |how| return switch (how) {
                .code => |code| code,
                .signal => null,
            };
            const late = if (begun) |from| late: {
                const now = sys.tryAwakeNs() catch break :late true;
                break :late now - from >= @as(u64, self.session_timeout_ms) * std.time.ns_per_ms;
            } else true;
            if (late or self.stopped()) {
                _ = c.kill(pid, c.SIG.KILL);
                _ = spawn.wait(pid) catch |err| switch (err) {
                    // Nothing more can be done for a child that cannot be waited for.
                    error.WaitFailed => {},
                };
                return null;
            }
            sys.sleepMs(5);
        }
    }

    /// Says why the script did not reach the computer, as the stage the build failed at
    /// (`builder.Report.stage`).
    fn say(log: ?sys.Fd, comptime why: []const u8, args: anytype) void {
        const fd = log orelse return;
        var buf: [256]u8 = undefined;
        const line = std.fmt.bufPrint(&buf, builder.failed_at ++ stage ++ " (" ++ why ++ ")\n", args) catch return;
        sys.writeAll(fd, line) catch |err| switch (err) {
            // The log is not there to hold it: the build fails all the same.
            error.WriteFailed => {},
        };
    }
};

/// The arguments of one start, each ended by a zero byte, in one buffer.
pub const Args = struct {
    ptrs: [40]?[*:0]const u8 = @splat(null),
    count: usize = 0,
    text: [8 * sys.path_max]u8 = undefined,
    used: usize = 0,

    /// The argument at `i`.
    pub fn get(a: *const Args, i: usize) []const u8 {
        return std.mem.span(a.ptrs[i].?);
    }

    fn list(a: *const Args) [*:null]const ?[*:0]const u8 {
        return a.ptrs[0..a.count :null].ptr;
    }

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
