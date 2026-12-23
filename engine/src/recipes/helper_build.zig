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
//! The script powers the computer off when it ends, well or not, and the helper ends with it.
//! `poll` then moves the disk back to where the builder checks it, and removes the folder. What
//! the script printed is on the computer's console, which its helper logs in the folder: it goes
//! to the build's log before the folder does. A helper that is ended early leaves its folder
//! removed too, disk included. When the `ravine` that builds is
//! killed, the folder and its disk stay: `owner`, a file in it that only that process held locked,
//! says so to the next build, which removes them once no helper runs there.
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
const proc = io.proc;
const lease = helper_daemon.lease;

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

/// The file of a build computer's folder that the process it belongs to holds locked.
const owner_file = "owner";

/// What a build computer's console holds is kept from its end, up to this.
const console_kept = 1024 * 1024;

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
    /// The folder of the build's log, and the log's name in it.
    log_dir_buf: sys.PathBuf = undefined,
    log_dir_len: usize = 0,
    log_name_buf: [64]u8 = undefined,
    log_name_len: usize = 0,
    /// The lock of the folder's `owner`, held while the build computer is this runner's.
    owner: ?store.FileLock = null,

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
        const log_dir = sys.pathZ(&self.log_dir_buf, "{s}", .{std.fs.path.dirname(launch.log_path) orelse "."}) catch return error.RunnerFailed;
        self.log_dir_len = log_dir.len;
        const log_name = std.fmt.bufPrint(&self.log_name_buf, "{s}", .{std.fs.path.basename(launch.log_path)}) catch return error.RunnerFailed;
        self.log_name_len = log_name.len;
        var disk_buf: sys.PathBuf = undefined;
        const disk = sys.pathZ(&disk_buf, "{s}/{s}", .{ dir, store.disk_file }) catch return error.RunnerFailed;

        sys.mkdirPrivate(data) catch return error.RunnerFailed;
        sys.mkdirPrivate(computers) catch return error.RunnerFailed;
        self.claimFolder(data, computers, dir) catch return error.RunnerFailed;
        errdefer self.letGo();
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

    /// Makes the folder `dir`, marked as this process's, and removes those of processes that
    /// ended. One build at a time does so: no folder is taken for left between its making and its
    /// mark.
    fn claimFolder(self: *HelperBuildRunner, data: [:0]const u8, computers: [:0]const u8, dir: [:0]const u8) error{Failed}!void {
        const s = &sys.real;
        var buf: sys.PathBuf = undefined;
        var turn = store.FileLock.acquire(s, sys.pathZ(&buf, "{s}/build.lock", .{data}) catch return error.Failed, 10_000, 10, null) catch return error.Failed;
        defer turn.release();
        sweepLeft(computers);
        sys.mkdirExclusive(dir) catch return error.Failed;
        errdefer removeFolder(dir);
        self.owner = store.FileLock.acquire(s, sys.pathZ(&buf, "{s}/{s}", .{ dir, owner_file }) catch return error.Failed, 0, 1, null) catch return error.Failed;
    }

    /// Removes the build computer's folder, and then its mark is no one's.
    fn letGo(self: *HelperBuildRunner) void {
        removeFolder(self.folder());
        if (self.owner) |*o| o.release();
        self.owner = null;
    }

    /// Starts `ravine-helper run` for computer `id` of the build's data directory.
    fn start(self: *HelperBuildRunner, id: u64, data: [:0]const u8, launch: *const builder.BuildLaunch) error{ StartFailed, ArgvFull }!c.pid_t {
        var hex: [16]u8 = undefined;
        lease.hex16(&hex, id);
        var generation_buf: [20]u8 = undefined;
        const generation_text = std.fmt.bufPrint(&generation_buf, "{d}", .{generation}) catch return error.StartFailed;
        var cpus_buf: [4]u8 = undefined;
        const cpus_text = std.fmt.bufPrint(&cpus_buf, "{d}", .{launch.cpus}) catch return error.StartFailed;
        var mem_buf: [12]u8 = undefined;
        const mem_text = std.fmt.bufPrint(&mem_buf, "{d}", .{launch.mem_mib}) catch return error.StartFailed;

        var args: Args = .{};
        for ([_][]const u8{ self.cfg.helper_bin, "run", "--computer", &hex, "--data", data, "--generation", generation_text, "--cpus", cpus_text, "--mem", mem_text }) |arg| try args.push(arg);
        for ([_][2][]const u8{
            .{ "--libkrun", self.cfg.libkrun_path },
            .{ "--gvproxy", self.cfg.gvproxy_path },
            .{ "--kernel", self.cfg.kernel_path },
        }) |pair| {
            if (pair[1].len == 0) continue;
            try args.push(pair[0]);
            try args.push(pair[1]);
        }

        // Appended to, as the delivery's own lines are: neither writes over the other's.
        const log_fd = sys.open(launch.log_path, .append_create) catch return error.StartFailed;
        defer sys.close(log_fd);
        const prog = std.mem.span(args.ptrs[0] orelse return error.StartFailed);
        return proc.spawn(.{
            .path = prog,
            .argv = args.ptr(),
            // A fixed `PATH` and a locale: nothing the engine was given reaches the helper.
            .env = &proc.clean_env,
            .stdin = .dev_null,
            .stdout = .{ .fd = log_fd },
            .stderr = .{ .fd = log_fd },
            .new_pgroup = true,
        }) catch return error.StartFailed;
    }

    fn doPoll(ctx: *anyopaque) builder.ChildStatus {
        const self: *HelperBuildRunner = @ptrCast(@alignCast(ctx));
        if (self.reaped) return self.status;
        const ended = proc.tryWait(self.pid) orelse return .running;
        self.reaped = true;
        const clean = switch (ended) {
            .exited => |code| code == 0,
            .signalled, .gone => false,
        };
        self.keepConsole();
        self.status = if (clean and self.returnDisk()) .exited_ok else .exited_failed;
        self.letGo();
        return self.status;
    }

    /// Moves the built disk back to where the builder checks it.
    fn returnDisk(self: *HelperBuildRunner) bool {
        var disk_buf: sys.PathBuf = undefined;
        const disk = sys.pathZ(&disk_buf, "{s}/{s}", .{ self.folder(), store.disk_file }) catch return false;
        sys.rename(disk, self.home()) catch return false;
        return true;
    }

    /// Puts the end of the computer's console in the build's log: what the script printed, and
    /// what the kernel said last. It goes before what the helper and `ssh` said, so that the
    /// reason a computer did not start is still the end of the log. A console or a log that does
    /// not read leaves the log as it is.
    fn keepConsole(self: *const HelperBuildRunner) void {
        const gpa = std.heap.page_allocator;
        var console_buf: sys.PathBuf = undefined;
        const console = sys.open(sys.pathZ(&console_buf, "{s}/console.log", .{self.folder()}) catch return, .read) catch return;
        defer sys.close(console);
        const size = (sys.fstat(console) catch return).size;
        const log_dir = self.log_dir_buf[0..self.log_dir_len :0];
        const log_name = self.log_name_buf[0..self.log_name_len];
        var log_buf: sys.PathBuf = undefined;
        const said = sys.readFileAlloc(gpa, sys.pathZ(&log_buf, "{s}/{s}", .{ log_dir, log_name }) catch return, console_kept) catch return;
        defer gpa.free(said);
        const text = gpa.alloc(u8, console_kept + said.len) catch return;
        defer gpa.free(text);
        const n = sys.preadFull(console, text[0..console_kept], size -| console_kept) catch return;
        @memcpy(text[n..][0..said.len], said);
        sys.writeFileAtomic(log_dir, log_name, text[0 .. n + said.len]) catch |err| switch (err) {
            error.WriteFailed, error.NameTooLong => {},
        };
    }

    fn doKillAndWait(ctx: *anyopaque) void {
        const self: *HelperBuildRunner = @ptrCast(@alignCast(ctx));
        self.end();
    }

    /// Ends the helper (and its process group) and removes its folder, the disk in it too: a
    /// build that is ended keeps nothing.
    fn end(self: *HelperBuildRunner) void {
        if (!self.reaped and self.pid > 0) {
            proc.killGroup(self.pid, c.SIG.KILL);
            _ = proc.wait(self.pid);
            self.keepConsole();
        }
        self.reaped = true;
        self.status = .exited_failed;
        self.letGo();
    }
};

// ---------------------------------------------------------------------------------------------
// The script sent over SSH
// ---------------------------------------------------------------------------------------------

/// What the build computer runs with the script on its standard input, as root: it keeps the
/// script in `/run`, which is memory, and starts it as a unit of its own. The build then goes
/// on once the session ends, and what it prints reaches the console, whose end is kept in the
/// build's log.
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
    pub fn arguments(t: *const SshSession, args: *Args, command: []const u8) error{ StartFailed, ArgvFull }!void {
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
        for ([_][]const u8{ t.ssh_path, "-F", "/dev/null", "-T" }) |arg| try args.push(arg);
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
            try args.push("-o");
            try args.push(option);
        }
        for ([_][]const u8{ "-i", t.identity, "-l", guest_user, alias, command }) |arg| try args.push(arg);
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
        const pid = start: {
            const prog = std.mem.span(args.ptrs[0] orelse break :start null);
            break :start proc.spawn(.{
                .path = prog,
                .argv = args.ptr(),
                .env = &proc.clean_env,
                .stdin = .{ .fd = ends[1] },
                .stdout = if (out) |fd| .{ .fd = fd } else .dev_null,
                .stderr = if (out) |fd| .{ .fd = fd } else .dev_null,
                .new_pgroup = true,
            }) catch null;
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

    /// Waits for the ssh `pid` and gives its exit code; null when a signal ended it, or its
    /// process group was killed here because it outlasted its time or the build was called off.
    fn ended(self: *const SshDeliver, pid: c.pid_t) ?u8 {
        const deadline: ?socket.Deadline = socket.Deadline.afterMs(self.session_timeout_ms) catch null;
        while (true) {
            if (proc.tryWait(pid)) |how| return switch (how) {
                .exited => |code| code,
                .signalled, .gone => null,
            };
            const late = if (deadline) |dl| dl.expired() else true;
            if (late or self.stopped()) {
                proc.killGroup(pid, c.SIG.KILL);
                _ = proc.wait(pid);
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

/// The arguments of one start.
pub const Args = proc.Argv(39, 8 * sys.path_max);

/// Removes a build computer's folder, `{data}/computers/c-<hex16>`, what the helper left in it, one
/// folder deep, and its sockets. What cannot be removed stays in the build's own data directory, where
/// nothing reads it.
fn removeFolder(dir: [:0]const u8) void {
    const computers = std.fs.path.dirnamePosix(dir) orelse "";
    const name = std.fs.path.basenamePosix(dir);
    if (std.fs.path.dirnamePosix(computers)) |data| if (std.fmt.parseInt(u64, name[@min(2, name.len)..], 16)) |id| {
        const sockets: helper_daemon.control.Sockets = .{ .data_dir = data, .computer = id };
        sockets.remove() catch |err| switch (err) {
            error.WriteFailed => {},
        };
    } else |err| switch (err) {
        error.InvalidCharacter, error.Overflow => {},
    };
    sys.removeTreeQuiet(std.heap.page_allocator, dir, 1);
}

/// Removes the folders of build computers whose process ended without removing them, disk
/// included, but for one whose helper runs on: it ends with its script, and a later build removes
/// its folder. One that names no owner is left while anything in it changed lately
/// (`store.changedLately`).
fn sweepLeft(computers: [:0]const u8) void {
    const gpa = std.heap.page_allocator;
    const names = sys.listDir(gpa, computers) catch return;
    defer sys.freeNames(gpa, names);
    for (names) |name| {
        if (!store.isMadeName(name, "c-")) continue;
        var buf: sys.PathBuf = undefined;
        const dir = sys.pathZ(&buf, "{s}/{s}", .{ computers, name }) catch continue;
        // Looked at without following a link: what one names is not a build's.
        const info = sys.stat(dir) catch continue;
        if (info.kind != .directory or info.uid != sys.geteuid()) continue;
        var mark_buf: sys.PathBuf = undefined;
        const owner = store.ownerOf(&sys.real, sys.pathZ(&mark_buf, "{s}/{s}", .{ dir, owner_file }) catch continue);
        const helper = store.ownerOf(&sys.real, sys.pathZ(&mark_buf, "{s}/{s}", .{ dir, helper_daemon.lock.file_name }) catch continue);
        if (owner == .held or helper == .held) continue;
        if (owner == .unmarked and folderChangedLately(gpa, dir)) continue;
        removeFolder(dir);
    }
}

/// Whether `dir`, or anything it holds, changed lately.
fn folderChangedLately(gpa: std.mem.Allocator, dir: [:0]const u8) bool {
    if (store.changedLately(&sys.real, dir)) return true;
    const names = sys.listDir(gpa, dir) catch return true;
    defer sys.freeNames(gpa, names);
    for (names) |name| {
        var buf: sys.PathBuf = undefined;
        if (store.changedLately(&sys.real, sys.pathZ(&buf, "{s}/{s}", .{ dir, name }) catch return true)) return true;
    }
    return false;
}
