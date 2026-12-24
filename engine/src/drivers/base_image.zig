//! First-start Ubuntu base-image acquisition and offline prep manager (`computer-image`,
//! `computers-linux-main-on-a-mac`, TLA+ model `research/2026-12-08-base-image-prep-tla/`). The
//! image is the host architecture's: arm64 on a Mac, amd64 on x86_64 Linux (`defaultImageSpec`).
//!
//! Zero host tools beyond `ravine-helper` + bundled libkrun + guest kernel are required:
//! - Resumable HTTPS download (`download.zig`) pinned by SHA-256 with mirror fallback
//! - Pure-Zig qcow2 v3 -> whole-disk ext4 conversion + `/etc/fstab` edit (`storage.diskprep`)
//! - Pure-Zig Ed25519 keypair generation (`ssh.keygen`), once for the machine: an image prepared
//!   again signs in the key the machine has, and beside it the keys of the other machines the
//!   user let in (`ssh.clients`)
//! - Pure-Zig ISO 9660 + Rock Ridge + Joliet `cidata` seed builder embedding `guest-setup.sh`
//!   (`seed_iso.zig`)
//! - Offline `ravine-helper` prep boot monitored via pure-Zig SSH host-key handshake
//!   (`ssh.hostkey.peekHostKey`) + clean `shutdown\n` over `ctl.sock`
//! - Crash-safe ordered publish under exclusive `prep.lock`: keys flushed and dir-fsynced
//!   strictly before `disk.raw` is atomically renamed into place.

const std = @import("std");
const builtin = @import("builtin");
const io = @import("io");
const helper_daemon = @import("helper_daemon");
const storage = @import("storage");
const ssh = @import("ssh");
const seed_iso = @import("seed_iso.zig");
const download = @import("download.zig");
const peer = @import("peer.zig");

const c = std.c;
const sys = io.sys;
const proc = io.proc;
const socket = io.socket;

pub const Error = error{
    /// No internet connection or mirrors unreachable; `status.json` states what must be downloaded
    /// and how large it is.
    Offline,
    /// Downloaded image failed pinned SHA-256 verification.
    ChecksumMismatch,
    /// qcow2 / GPT / ext4 conversion or post-prep verification refused the image.
    ImageRefused,
    /// Offline `ravine-helper` prep boot failed, crashed, or timed out.
    PrepFailed,
    /// Required runtime asset (`ravine-helper` or the guest kernel) is missing.
    RuntimeMissing,
    /// Local volume is full (`ENOSPC`).
    NoSpace,
    /// Cancellation requested while acquisition was in flight.
    Cancelled,
    /// Other local I/O failure.
    IoFailed,
    OutOfMemory,
};

/// One architecture's Ubuntu 26.04 LTS cloud image in Canonical's immutable release-20261129.
pub const PinnedImage = struct {
    /// Ubuntu's name of the architecture: `arm64` or `amd64`.
    arch: []const u8,
    display_name: []const u8,
    primary_url: []const u8,
    mirror_url: []const u8,
    /// From Canonical's official release-20261129/SHA256SUMS.
    sha256_hex: []const u8,
    expected_bytes: u64,
};

/// The image of an arm64 guest (~928 MB).
pub const arm64_image: PinnedImage = .{
    .arch = "arm64",
    .display_name = "Ubuntu 26.04 LTS arm64 cloud image",
    .primary_url = "https://cloud-images.ubuntu.com/releases/resolute/release-20261129/ubuntu-26.04-server-cloudimg-arm64.img",
    .mirror_url = "https://github.com/amontlabs/ravine/releases/download/ubuntu-base-26.04-20261129/ubuntu-26.04-server-cloudimg-arm64.img",
    .sha256_hex = "acb311a9343b123eab094ffd2bc21ba29dea96a39d40f24f0aff3feef1492a89",
    .expected_bytes = 928_380_928,
};

/// The image of an x86_64 guest (~846 MB).
pub const amd64_image: PinnedImage = .{
    .arch = "amd64",
    .display_name = "Ubuntu 26.04 LTS amd64 cloud image",
    .primary_url = "https://cloud-images.ubuntu.com/releases/resolute/release-20261129/ubuntu-26.04-server-cloudimg-amd64.img",
    .mirror_url = "https://github.com/amontlabs/ravine/releases/download/ubuntu-base-26.04-20261129/ubuntu-26.04-server-cloudimg-amd64.img",
    .sha256_hex = "28e6cfe70a195c262710462f8047639f7948b48adcb4a3f1417fe1a53850ab6d",
    .expected_bytes = 845_607_424,
};

/// The image a host of `arch` boots: a guest has its host's architecture.
pub fn pinnedImage(arch: std.Target.Cpu.Arch) PinnedImage {
    return switch (arch) {
        .x86_64 => amd64_image,
        else => arm64_image,
    };
}

/// The image of the machine this is built for.
const host_image = pinnedImage(builtin.cpu.arch);

/// The pinned image of the machine this is built for: amd64 on x86_64, arm64 otherwise. The
/// same as `ImageSpec{}`, whose fields default to it.
pub fn defaultImageSpec() ImageSpec {
    return .{};
}

/// Pinned Ubuntu 26.04 LTS cloud image specification (immutable Canonical release-20261129). The
/// image's fields default to the host architecture's (`pinnedImage`).
pub const ImageSpec = struct {
    /// Human-readable description shown in offline/progress diagnostics.
    display_name: []const u8 = host_image.display_name,
    /// Primary official immutable Canonical download URL.
    primary_url: []const u8 = host_image.primary_url,
    /// Unmodified mirror fallback URL in case Canonical prunes an older point release.
    mirror_url: ?[]const u8 = host_image.mirror_url,
    /// Pinned 64-hex SHA-256 from Canonical's official release-20261129/SHA256SUMS.
    sha256_hex: []const u8 = host_image.sha256_hex,
    /// Expected download size in bytes; 0 when it is not known.
    expected_bytes: u64 = host_image.expected_bytes,
    /// Sparse prepared base disk size (8 GiB, grown by cloud-init resize_rootfs).
    prepared_disk_bytes: u64 = 8 * 1024 * 1024 * 1024,
    /// Only for unit tests against a local loopback HTTP server.
    allow_http_loopback: bool = false,
};

/// Offline prep boot cmdline: disables `systemd-ssh-generator` (`systemd.ssh_auto=no`) so
/// `sshd-vsock.socket` cannot accept host connections before `cloud-init`'s `/run/ravine-prep.sh`
/// completes `guest-setup.sh`, online ext4 resize, and `/dev/vda` layout verification, and masks
/// `systemd-networkd-wait-online.service` in RAM for this offline boot so `cloud-final.service`
/// does not stall 120 s waiting for a NIC that is intentionally absent.
pub const prep_cmdline = "root=/dev/vda rw rootfstype=ext4 rootwait console=hvc0 lockdown=integrity systemd.ssh_auto=no systemd.mask=systemd-networkd-wait-online.service";

/// Parameters passed to the offline prep helper runner.
pub const PrepLaunch = struct {
    helper_bin: []const u8,
    kernel_path: []const u8,
    libkrun_path: []const u8,
    disk_path: [:0]const u8,
    seed_path: [:0]const u8,
    ssh_sock: [:0]const u8,
    ctl_sock: [:0]const u8,
    log_path: [:0]const u8,
    cpus: u8 = 4,
    mem_mib: u32 = 4096,
};

pub const ChildStatus = enum { running, exited_ok, exited_failed };

/// Process handle for a running offline prep boot (mockable in tests).
pub const PrepChild = struct {
    ctx: *anyopaque,
    poll_fn: *const fn (*anyopaque) ChildStatus,
    kill_and_wait_fn: *const fn (*anyopaque) void,

    pub fn poll(self: PrepChild) ChildStatus {
        return self.poll_fn(self.ctx);
    }
    pub fn killAndWait(self: PrepChild) void {
        self.kill_and_wait_fn(self.ctx);
    }
};

pub const PrepRunner = struct {
    ctx: *anyopaque,
    spawn_fn: *const fn (*anyopaque, PrepLaunch) Error!PrepChild,

    pub fn spawn(self: PrepRunner, launch: PrepLaunch) Error!PrepChild {
        return self.spawn_fn(self.ctx, launch);
    }
};

pub const Config = struct {
    /// What flushes the prepared disk and puts it and its keys in place.
    s: *const sys.Sys = &sys.real,
    /// Target path of the prepared base disk (e.g. `{data}/base/disk.raw`).
    base_disk_path: []const u8,
    /// Bundled or configured `ravine-helper` binary.
    helper_bin: []const u8,
    /// Bundled or configured Ravine Linux kernel: the arm64 `Image` on a Mac, the x86_64
    /// `vmlinux` on x86_64 Linux.
    kernel_path: []const u8,
    /// Optional explicit libkrun path (empty = helper default resolution).
    libkrun_path: []const u8 = "",
    /// Pinned image coordinates (may be overridden by `RAVINE_BASE_IMAGE_*` env vars).
    spec: ImageSpec = defaultImageSpec(),
    /// Whether `RAVINE_BASE_IMAGE_*` environment overrides are consulted.
    read_env_overrides: bool = true,
    /// Total wait limit for the offline prep boot to bring up SSH after setup completes.
    prep_timeout_ms: u32 = 300_000,
    /// Total wait limit after sending `shutdown\n` for `ravine-helper` to exit cleanly.
    shutdown_timeout_ms: u32 = 120_000,
    /// Poll interval while waiting for guest SSH / helper exit.
    poll_ms: u32 = 250,
    /// Optional cancellation flag checked across all stages.
    stopping: ?*const std.atomic.Value(bool) = null,
    /// Optional custom prep runner (null uses real `posix_spawn` of `ravine-helper`).
    prep_runner: ?PrepRunner = null,
    /// Whether to require `/etc/cloud/cloud-init.disabled` on the ext4 disk after prep boot.
    require_cloud_disabled: bool = true,
};

/// What `status.json` says while the image downloads.
const downloading_message = "Downloading Ubuntu 26.04 " ++ host_image.arch ++ " cloud image.";

/// What it says while the image is converted.
const converting_message = "Converting Ubuntu image to whole-disk ext4.";

/// In-process mutual exclusion guarding concurrent worker threads on the same process.
var in_process_mutex: sys.Mutex = .{};

/// Ensures `cfg.base_disk_path` exists and is fully prepared, verified, and accompanied by its
/// matching `id_ed25519` and `ssh_host_ed25519_key.pub`.
///
/// Safe for concurrent calls across threads and processes (`MutualExclusion`), crash-recoverable
/// at every step (`BaseImagePrep.tla`), and fast-paths immediately when `base_disk_path` is
/// already present (`AlreadyReady`, `PublishedDiskImmutable`).
pub fn ensureReady(gpa: std.mem.Allocator, cfg: Config) Error!void {
    var disk_buf: sys.PathBuf = undefined;
    const disk_path = sys.pathZ(&disk_buf, "{s}", .{cfg.base_disk_path}) catch return error.IoFailed;

    // Fast path without locking if disk is already published (non-empty regular file).
    if (nonEmptyRegularFile(disk_path)) return;

    var base_dir_buf: sys.PathBuf = undefined;
    const base_dir = sys.pathZ(&base_dir_buf, "{s}", .{std.fs.path.dirname(cfg.base_disk_path) orelse "."}) catch return error.IoFailed;
    sys.mkdirPrivate(base_dir) catch return error.IoFailed;

    // Serialize in-process threads first, then acquire cross-process flock (`prep.lock`).
    in_process_mutex.lock();
    defer in_process_mutex.unlock();
    var lock_buf: sys.PathBuf = undefined;
    var prep_lock = sys.FileLock.acquire(try pathIn(&lock_buf, base_dir, ssh.clients.lock_name), true) catch return error.IoFailed;
    defer prep_lock.release();

    // TLA+ `AlreadyReady`: re-check under lock (another thread/process may have published it).
    if (nonEmptyRegularFile(disk_path)) {
        cleanupTransientFiles(gpa, base_dir);
        writeStatus(base_dir, .ready, 0, 0, cfg.spec.display_name, "Base Linux image is ready.");
        return;
    }
    if (isStopped(cfg.stopping)) return error.Cancelled;

    // TLA+ `BeginAcquire`: always wipe stale prep.tmp from an earlier crashed prep boot.
    var prep_tmp_buf: sys.PathBuf = undefined;
    const prep_tmp = try pathIn(&prep_tmp_buf, base_dir, "prep.tmp");
    endLeftBoot(gpa, prep_tmp);
    removeTmp(gpa, prep_tmp);

    var said: io.image_status.State = .downloading;
    const prep: Prep = .{ .gpa = gpa, .cfg = &cfg, .spec = resolveSpec(cfg), .base_dir = base_dir, .tmp = prep_tmp, .said = &said };
    prepare(&prep, disk_path) catch |err| {
        prep.sayFailed(err);
        return err;
    };
}

/// Makes the prepared disk at `disk_path`, under `prep.lock`.
fn prepare(prep: *const Prep, disk_path: [:0]const u8) Error!void {
    const gpa = prep.gpa;
    const cfg = prep.cfg;
    const base_dir = prep.base_dir;
    const prep_tmp = prep.tmp;
    // This machine's key and the one it signs others with: a server added while the image is fetched,
    // and a machine that adds this one, ask for them, and cannot make them, the lock being held. The
    // prep boot puts them in the image, and says it when they are damaged or could not be made.
    var line_buf: [ssh.clients.line_len]u8 = undefined;
    _ = ssh.clients.ensureIdentityLocked(gpa, base_dir, &line_buf) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Busy, error.Damaged, error.EntropyFailed, error.WriteFailed, error.NameTooLong => {},
    };
    if (ssh.cert.ensureCaInBaseLocked(gpa, base_dir)) |ca| {
        var held = ca;
        held.deinit(gpa);
    } else |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Busy, error.Damaged, error.Untrusted, error.ImageTrustsNone, error.EntropyFailed, error.ReadFailed, error.WriteFailed, error.NameTooLong => {},
    }
    const digest = download.parseHexSha256(prep.spec.sha256_hex) orelse return prep.failed(error.Offline, "The Linux image's SHA-256 checksum is not 64 hexadecimal digits.");
    const rootfs_name = convertedName(&digest);
    var rootfs_buf: sys.PathBuf = undefined;
    const rootfs_path = try pathIn(&rootfs_buf, base_dir, &rootfs_name);
    if (!nonEmptyRegularFile(rootfs_path)) {
        // One made from another image is of no use to this one, and takes the room it needs.
        removeConverted(gpa, base_dir);
        var img_buf: sys.PathBuf = undefined;
        const img_path = try pathIn(&img_buf, base_dir, "ubuntu.img");
        try prep.fetchImage();
        if (isStopped(cfg.stopping)) return error.Cancelled;
        try prep.convertImage(img_path, rootfs_path);
        // Now that the converted image is durable, reclaim space from the qcow2 archive.
        unlinkQuiet(img_path);
    }
    if (isStopped(cfg.stopping)) return error.Cancelled;

    // The isolated offline prep boot in `{base_dir}/prep.tmp/`.
    if (cfg.helper_bin.len == 0 or cfg.kernel_path.len == 0) return error.RuntimeMissing;
    prep.status(.preparing, 0, 3, "Starting offline Linux setup.");
    sys.mkdirExclusive(prep_tmp) catch return error.IoFailed;
    errdefer sys.removeTreeQuiet(gpa, prep_tmp, 4);

    const instance = try prep.stageBoot(rootfs_path);
    const host_key = try prep.boot(&instance);
    try prep.verifyDisk();
    try prep.publish(&host_key, disk_path);

    // `FinishCleanup`: remove temporary prep artifacts & the converted image.
    cleanupTransientFiles(gpa, base_dir);
    prep.status(.ready, prep.spec.expected_bytes, prep.spec.expected_bytes, "Base Linux image is ready.");
}

/// One preparation under way, under `prep.lock`. Its steps are those of `ensureReady`, in order.
const Prep = struct {
    gpa: std.mem.Allocator,
    cfg: *const Config,
    spec: ImageSpec,
    base_dir: [:0]const u8,
    /// `{base_dir}/prep.tmp`: what the prep boot reads and writes, and what is then published.
    tmp: [:0]const u8,
    /// The last state written to `status.json`.
    said: *io.image_status.State,

    const disk_name = "disk.raw";
    const seed_name = "seed.iso";
    const host_key_name = "ssh_host_ed25519_key.pub";

    fn status(p: *const Prep, state: io.image_status.State, done: u64, total: u64, message: []const u8) void {
        p.said.* = state;
        writeStatus(p.base_dir, state, done, total, p.spec.display_name, message);
    }

    /// Says in `status.json` why the preparation failed, and gives `err` back.
    fn failed(p: *const Prep, err: Error, message: []const u8) Error {
        p.status(.failed, 0, p.spec.expected_bytes, message);
        return err;
    }

    /// Says that the preparation ended with `err`, unless what failed said why already: one that
    /// ended is never shown as under way. A cancelled one goes on when the engine starts again.
    fn sayFailed(p: *const Prep, err: Error) void {
        switch (p.said.*) {
            .failed, .offline, .ready => return,
            .downloading, .converting, .preparing => {},
        }
        p.status(.failed, 0, p.spec.expected_bytes, switch (err) {
            error.Cancelled => return,
            error.NoSpace => "Not enough free disk space to prepare the Linux image.",
            error.RuntimeMissing => "Ravine's helper or its Linux kernel was not found, so the Linux image cannot be prepared.",
            error.ImageRefused => "The prepared Linux image did not pass its checks and was removed.",
            error.PrepFailed => "The offline Linux setup could not be run.",
            error.IoFailed => "The Linux image could not be written to Ravine's data folder.",
            error.OutOfMemory => "Not enough memory to prepare the Linux image.",
            error.Offline, error.ChecksumMismatch => "The Linux image could not be downloaded.",
        });
    }

    /// Stage 1: the resumable pinned-SHA256 download into `{base_dir}/ubuntu.img`.
    fn fetchImage(p: *const Prep) Error!void {
        const spec = &p.spec;
        const mirror = spec.mirror_url orelse "";
        const urls = [_][]const u8{ spec.primary_url, mirror };
        var progress: ProgressCtx = .{
            .base_dir = p.base_dir,
            .display_name = spec.display_name,
            .expected_bytes = spec.expected_bytes,
            .last_reported = 0,
        };
        p.status(.downloading, 0, spec.expected_bytes, downloading_message);
        download.fetchVerified(p.gpa, .{
            .urls = urls[0..if (mirror.len > 0) 2 else 1],
            .expected_sha256_hex = spec.sha256_hex,
            .expected_size = if (spec.expected_bytes > 0) spec.expected_bytes else null,
            .dir_path = p.base_dir,
            .dest_name = "ubuntu.img",
            .part_name = "ubuntu.img.part",
            .stopping = p.cfg.stopping,
            .progress_ctx = &progress,
            .on_progress = onDownloadProgress,
            .allow_http_loopback = spec.allow_http_loopback,
        }) catch |err| switch (err) {
            error.Offline => {
                var msg_buf: [320]u8 = undefined;
                p.status(.offline, 0, spec.expected_bytes, formatOfflineMessage(&msg_buf, spec.*));
                return error.Offline;
            },
            error.ChecksumMismatch => return p.failed(error.ChecksumMismatch, "Downloaded Ubuntu image did not match its pinned SHA-256 checksum and was deleted."),
            error.NoSpace => return p.failed(error.NoSpace, "Not enough free disk space to download the Ubuntu image."),
            error.Cancelled => return error.Cancelled,
            error.OutOfMemory => return error.OutOfMemory,
            error.HttpError, error.IoFailed, error.InvalidConfig => return p.failed(error.Offline, "Failed to download the Ubuntu base image."),
        };
    }

    /// Stage 2: Pure-Zig qcow2 v3 -> whole-disk ext4 + /etc/fstab patch + verification, durable
    /// at `rootfs_path` once this returns.
    fn convertImage(p: *const Prep, img_path: [:0]const u8, rootfs_path: [:0]const u8) Error!void {
        var progress: ProgressCtx = .{
            .base_dir = p.base_dir,
            .display_name = p.spec.display_name,
            .expected_bytes = 0,
            .last_reported = 0,
        };
        p.status(.converting, 0, 0, converting_message);
        var part_buf: sys.PathBuf = undefined;
        const part = try pathIn(&part_buf, p.base_dir, "rootfs.raw.part");
        errdefer unlinkQuiet(part);
        _ = storage.diskprep.convertUbuntuQcow2WithProgress(p.gpa, img_path, part, .{
            .ctx = &progress,
            .on_progress = onConvertProgress,
        }) catch |err| return switch (err) {
            error.NoSpace => error.NoSpace,
            error.OutOfMemory => error.OutOfMemory,
            error.Refused => p.failed(error.ImageRefused, "Ubuntu image failed whole-disk ext4 conversion checks."),
            error.IoFailed => error.IoFailed,
        };
        sys.rename(part, rootfs_path) catch return error.IoFailed;
        sys.flushDir(p.base_dir) catch return error.IoFailed;
    }

    /// The name of one prep boot: cloud-init's instance id, and its sockets' folder.
    const Instance = [16]u8;

    /// Puts in `prep.tmp/` what the prep boot takes: the machine's key pair, a copy of the rootfs
    /// grown to its full size, and the seed that sets the computer up.
    fn stageBoot(p: *const Prep, rootfs_path: [:0]const u8) Error!Instance {
        const gpa = p.gpa;
        // The machine's own Ed25519 SSH keypair: the one it has, which other machines may have
        // let in, or a new one for a machine that has none.
        var keypair = (ssh.clients.identity(gpa, p.base_dir) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
        }) orelse (ssh.keygen.generate(gpa, ssh.keygen.comment_default) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.EntropyFailed, error.IdentityElement => return error.PrepFailed,
        });
        defer keypair.deinit(gpa);

        // The keys of the other machines the user let in. A list that does not read lets no one in
        // by guesswork: the image is not prepared.
        const client_keys = ssh.clients.authorized(gpa, p.base_dir) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Damaged, error.Untrusted, error.ReadFailed, error.NameTooLong => return p.failed(error.PrepFailed, "authorized_clients.pub beside the base image is not a list of SSH keys that only you can write."),
        };
        defer gpa.free(client_keys);

        // The server's OpenSSH user CA (`user_ca` + `user_ca.pub`), created once under `prep.lock`
        // and never overwritten; its public key is trusted by every computer built from this image.
        var user_ca = ssh.cert.ensureCaInBaseLocked(gpa, p.base_dir) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Busy, error.Damaged, error.Untrusted, error.ImageTrustsNone, error.EntropyFailed, error.ReadFailed, error.WriteFailed, error.NameTooLong => return p.failed(error.PrepFailed, "user_ca beside the base image is damaged or could not be created."),
        };
        defer user_ca.deinit(gpa);

        var buf: sys.PathBuf = undefined;
        try writePrivateFileFlushed(try pathIn(&buf, p.tmp, ssh.clients.identity_name), keypair.private_pem, 0o600);
        try writePrivateFileFlushed(try pathIn(&buf, p.tmp, ssh.clients.public_name), keypair.public_line, 0o644);

        // Clone/copy the converted image -> `prep.tmp/disk.raw` and grow sparsely to `prepared_disk_bytes`.
        const disk = try pathIn(&buf, p.tmp, disk_name);
        try cloneOrCopyFile(rootfs_path, disk);
        if (p.spec.prepared_disk_bytes > 0) try growSparseIfSmaller(disk, p.spec.prepared_disk_bytes);

        // Build pure-Zig `cidata` cloud-init ISO embedding `guest-setup.sh` + layout check.
        var raw: [@sizeOf(Instance) / 2]u8 = undefined;
        sys.randomBytes(&raw) catch return error.PrepFailed;
        const instance: Instance = std.fmt.bytesToHex(raw, .lower);
        const iso = seedIso(gpa, &instance, keypair.public_line, client_keys, user_ca.public_line) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidName, error.InvalidInput => return error.PrepFailed,
        };
        defer gpa.free(iso);
        try writePrivateFileFlushed(try pathIn(&buf, p.tmp, seed_name), iso, 0o600);
        return instance;
    }

    /// Makes the folder of prep boot `instance`'s sockets, whose name nobody knew before, where no
    /// other user can make one of the same name first: in `prep.tmp/` when a socket's path fits
    /// there, else in a folder of this user's alone, and in `/tmp` only without one. One outside
    /// `prep.tmp/` is noted there before anything runs from it, so that the next preparation finds
    /// it should this process be killed (`endLeftBoot`).
    fn makeSocketsFolder(p: *const Prep, buf: *sys.PathBuf, instance: *const Instance) Error![:0]const u8 {
        const inside = try pathIn(buf, p.tmp, instance);
        if (inside.len + socket_room <= socket.helper_path_max) {
            sys.mkdirExclusive(inside) catch return error.IoFailed;
            return inside;
        }
        const dir = socketsOutside(buf, instance, sys.getenv("TMPDIR"), sys.getenv("XDG_RUNTIME_DIR")) orelse return error.IoFailed;
        sys.mkdirExclusive(dir) catch return error.IoFailed;
        errdefer sys.removeTreeQuiet(p.gpa, dir, 2);
        sys.writeFileAtomic(p.tmp, sockets_name, dir) catch return error.IoFailed;
        return dir;
    }

    /// Stage 3: boots what `stageBoot` staged, waits until its setup is done, and shuts it down
    /// cleanly. Returns the host key the computer made for itself.
    fn boot(p: *const Prep, instance: *const Instance) Error!ssh.hostkey.Key {
        const cfg = p.cfg;
        var sock_dir_buf: sys.PathBuf = undefined;
        const sock_dir = try p.makeSocketsFolder(&sock_dir_buf, instance);
        defer sys.removeTreeQuiet(p.gpa, sock_dir, 2);

        var ssh_sock_buf: sys.PathBuf = undefined;
        const ssh_sock = try pathIn(&ssh_sock_buf, sock_dir, "ssh.sock");
        var ctl_sock_buf: sys.PathBuf = undefined;
        const ctl_sock = try pathIn(&ctl_sock_buf, sock_dir, control_name);
        var disk_buf: sys.PathBuf = undefined;
        var seed_buf: sys.PathBuf = undefined;
        var log_buf: sys.PathBuf = undefined;
        var default_runner: PosixPrepRunner = .{};
        const runner = cfg.prep_runner orelse default_runner.runner();
        const child = try runner.spawn(.{
            .helper_bin = cfg.helper_bin,
            .kernel_path = cfg.kernel_path,
            .libkrun_path = cfg.libkrun_path,
            .disk_path = try pathIn(&disk_buf, p.tmp, disk_name),
            .seed_path = try pathIn(&seed_buf, p.tmp, seed_name),
            .ssh_sock = ssh_sock,
            .ctl_sock = ctl_sock,
            .log_path = try pathIn(&log_buf, p.base_dir, "prep.log"),
        });
        var child_reaped = false;
        defer if (!child_reaped) child.killAndWait();

        // Poll `ssh.sock` until guest `runcmd` finishes `guest-setup.sh` + layout check and starts sshd.
        var host_key: ssh.hostkey.Key = undefined;
        const boot_deadline = socket.Deadline.afterMs(cfg.prep_timeout_ms) catch null;
        while (true) {
            if (deadlinePassed(boot_deadline)) return p.failed(error.PrepFailed, "Timed out waiting for offline base-image preparation.");
            if (isStopped(cfg.stopping)) return error.Cancelled;
            switch (child.poll()) {
                .running => {},
                .exited_ok, .exited_failed => {
                    child_reaped = true;
                    return p.failed(error.PrepFailed, "Offline base-image prep helper exited before setup completed.");
                },
            }
            if (ssh.hostkey.peekHostKey(ssh_sock, 1000, &host_key)) |_| break else |err| switch (err) {
                error.Unreachable, error.TimedOut, error.Protocol, error.NoCommonAlgorithm, error.BadKey => {},
            }
            sys.sleepMs(cfg.poll_ms);
        }

        // Request clean ACPI/GPIO guest shutdown over `ctl.sock` (`SendShutdown`).
        p.status(.preparing, 1, 3, "Shutting down offline setup VM.");
        try sendShutdownLine(ctl_sock);

        // Wait for `ravine-helper` to exit 0 after guest cleanly unmounts ext4 (`HelperCleanExit`).
        const stop_deadline = socket.Deadline.afterMs(cfg.shutdown_timeout_ms) catch null;
        while (!deadlinePassed(stop_deadline)) switch (child.poll()) {
            .running => sys.sleepMs(cfg.poll_ms),
            .exited_ok => {
                child_reaped = true;
                return host_key;
            },
            .exited_failed => {
                child_reaped = true;
                return p.failed(error.PrepFailed, "Offline prep helper failed during shutdown.");
            },
        };
        return p.failed(error.PrepFailed, "Timed out waiting for offline prep helper to shut down.");
    }

    /// Verifies the prepared disk: clean whole-disk ext4 (no dirty journal, no MBR/GPT) that holds
    /// the setup's marker. It is durable once this returns.
    fn verifyDisk(p: *const Prep) Error!void {
        p.status(.preparing, 2, 3, "Checking whole-disk ext4 image.");
        var buf: sys.PathBuf = undefined;
        const fd = sys.open(try pathIn(&buf, p.tmp, disk_name), .read) catch return error.IoFailed;
        defer sys.close(fd);
        _ = storage.diskprep.checkWholeDiskExt4(p.gpa, fd) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.NoSpace => return error.NoSpace,
            error.Refused, error.IoFailed => return error.ImageRefused,
        };
        if (p.cfg.require_cloud_disabled) {
            const has_marker = storage.diskprep.hasRegularFile(p.gpa, fd, "/etc/cloud/cloud-init.disabled") catch return error.ImageRefused;
            if (!has_marker) return error.ImageRefused;
        }
        // What the helper wrote of the disk is durable before the disk is given its name.
        p.cfg.s.flush(fd) catch return error.IoFailed;
    }

    /// Stage 4: Atomic ordered publish (EXACT TLA+ order: `PublishKeys` -> flushDir ->
    /// `PublishDisk` -> flushDir). Once `disk.raw` lands, matching keys are already durable.
    fn publish(p: *const Prep, host_key: *const ssh.hostkey.Key, disk_path: [:0]const u8) Error!void {
        const s = p.cfg.s;
        var from_buf: sys.PathBuf = undefined;
        var to_buf: sys.PathBuf = undefined;
        var line_buf: [ssh.hostkey.pubkey_line_max_len]u8 = undefined;
        const line = ssh.hostkey.publicKeyLine(&line_buf, host_key) orelse return error.PrepFailed;
        try writePrivateFileFlushed(try pathIn(&from_buf, p.tmp, host_key_name), line, 0o644);

        for ([_][]const u8{ ssh.clients.identity_name, ssh.clients.public_name, host_key_name }) |name| {
            s.rename(try pathIn(&from_buf, p.tmp, name), try pathIn(&to_buf, p.base_dir, name)) catch return error.IoFailed;
        }
        s.flushDir(p.base_dir) catch return error.IoFailed;
        s.rename(try pathIn(&from_buf, p.tmp, disk_name), disk_path) catch return error.IoFailed;
        s.flushDir(p.base_dir) catch return error.IoFailed;
    }
};

/// The file of `prep.tmp/` that names the folder of the prep boot's sockets, when it is elsewhere.
const sockets_name = "sockets";
const sockets_prefix = "ravine-prep-";
const control_name = "ctl.sock";
/// The directory every user may make folders in, each of which stays its maker's.
const shared_tmp = "/tmp";
/// What a socket adds to its folder's path at most: the helper makes its own as `.t<16 hex>` first.
const socket_room = "/.t".len + 16;

/// Whether `path`, looked at without following a link, is a real folder of this user that nobody
/// else can enter.
fn ownFolder(path: [:0]const u8) bool {
    const info = sys.stat(path) catch return false;
    return switch (info.kind) {
        .directory => info.uid == sys.geteuid() and !info.sharedWithOthers(),
        .file, .socket, .symlink, .other => false,
    };
}

/// Where the sockets of prep boot `instance` go outside `prep.tmp/`: the first of `tmpdir` and
/// `runtime_dir` that is this user's alone and leaves room for a socket's path, else the shared one.
fn socketsOutside(buf: *sys.PathBuf, instance: *const Prep.Instance, tmpdir: ?[]const u8, runtime_dir: ?[]const u8) ?[:0]const u8 {
    for ([_]?[]const u8{ tmpdir, runtime_dir, shared_tmp }, 0..) |given, i| {
        const parent = std.mem.trimEnd(u8, given orelse continue, "/");
        const is_last = i == 2;
        if (!is_last and !isPrivate(parent)) continue;
        const dir = sys.pathZ(buf, "{s}/" ++ sockets_prefix ++ "{s}", .{ parent, instance }) catch continue;
        if (dir.len + socket_room <= socket.helper_path_max) return dir;
    }
    return null;
}

/// Whether the folder of a prep boot's sockets may be in `parent`: one only this user can write, or
/// the shared one.
fn mayHoldSockets(parent: []const u8) bool {
    return std.mem.eql(u8, parent, shared_tmp) or isPrivate(parent);
}

/// Whether `parent` is the path of a folder of this user's alone.
fn isPrivate(parent: []const u8) bool {
    var buf: sys.PathBuf = undefined;
    return std.mem.startsWith(u8, parent, "/") and ownFolder(sys.pathZ(&buf, "{s}", .{parent}) catch return false);
}

fn isInstance(name: []const u8) bool {
    if (name.len != @sizeOf(Prep.Instance)) return false;
    for (name) |b| switch (b) {
        '0'...'9', 'a'...'f' => {},
        else => return false,
    };
    return true;
}

/// Ends the prep boot of a process that was killed under it: its computer would wait for a
/// shutdown nobody sends, and keep its memory. The caller has `prep.lock`, so none that is under
/// way is one of this folder. Its sockets' folder is in `prep.tmp/`, or named there; since then the
/// machine may have restarted and another user made something of that name, so what is not a folder
/// this engine makes is left alone.
fn endLeftBoot(gpa: std.mem.Allocator, prep_tmp: [:0]const u8) void {
    if (!ownFolder(prep_tmp)) return;
    const names = sys.listDir(gpa, prep_tmp) catch return;
    defer sys.freeNames(gpa, names);
    var buf: sys.PathBuf = undefined;
    for (names) |name| if (isInstance(name)) endSockets(gpa, pathIn(&buf, prep_tmp, name) catch continue);

    const noted = sys.readFileAlloc(gpa, pathIn(&buf, prep_tmp, sockets_name) catch return, sys.path_max) catch return;
    defer gpa.free(noted);
    const slash = std.mem.lastIndexOfScalar(u8, noted, '/') orelse return;
    const name = noted[slash + 1 ..];
    if (!std.mem.startsWith(u8, name, sockets_prefix) or !isInstance(name[sockets_prefix.len..])) return;
    if (!mayHoldSockets(noted[0..slash])) return;
    endSockets(gpa, sys.pathZ(&buf, "{s}", .{noted}) catch return);
}

/// Kills the helper that listens in the sockets' folder `dir` (`peer`), and removes the folder; one
/// that is not this user's alone is left as it is.
fn endSockets(gpa: std.mem.Allocator, dir: [:0]const u8) void {
    if (!ownFolder(dir)) return;
    var buf: sys.PathBuf = undefined;
    const path = pathIn(&buf, dir, control_name) catch return;
    const is_socket = if (sys.stat(path)) |info| switch (info.kind) {
        .socket => info.uid == sys.geteuid(),
        .file, .directory, .symlink, .other => false,
    } else |_| false;
    if (is_socket) if (peer.Peer.at(path, sys.geteuid())) |found| {
        var helper = found;
        defer helper.close();
        // One that ended since is not there to end.
        _ = helper.kill();
    };
    sys.removeTreeQuiet(gpa, dir, 2);
}

/// Removes `prep.tmp/`; what stands there in its place, a link say, goes and what it names stays.
fn removeTmp(gpa: std.mem.Allocator, prep_tmp: [:0]const u8) void {
    const info = sys.stat(prep_tmp) catch return;
    switch (info.kind) {
        .directory => sys.removeTreeQuiet(gpa, prep_tmp, 4),
        .file, .socket, .symlink, .other => unlinkQuiet(prep_tmp),
    }
}

/// The `cidata` volume of prep boot `instance`, which lets in the machine's key and
/// `client_keys` and trusts the user CA `ca_line`.
fn seedIso(gpa: std.mem.Allocator, instance: []const u8, public_line: []const u8, client_keys: []const u8, ca_line: []const u8) seed_iso.Error![]u8 {
    const user_data = try seed_iso.buildPrepUserData(gpa, public_line, client_keys, ca_line);
    defer gpa.free(user_data);
    const meta_data = try seed_iso.buildPrepMetaData(gpa, instance);
    defer gpa.free(meta_data);
    return seed_iso.buildCidIso(gpa, user_data, meta_data);
}

fn pathIn(buf: *sys.PathBuf, dir: []const u8, name: []const u8) error{IoFailed}![:0]const u8 {
    return sys.pathZ(buf, "{s}/{s}", .{ dir, name }) catch error.IoFailed;
}

/// Formats a plain-English offline diagnostic naming what needs downloading and how large it is.
pub fn formatOfflineMessage(buf: []u8, spec: ImageSpec) []const u8 {
    if (spec.expected_bytes == 0) {
        return std.fmt.bufPrint(buf, "No internet connection. Ravine needs to download {s} before creating the first Linux computer.", .{spec.display_name}) catch
            "No internet connection. Ravine needs to download the Ubuntu base image.";
    }
    const mb = (spec.expected_bytes + (1000 * 1000) / 2) / (1000 * 1000);
    return std.fmt.bufPrint(
        buf,
        "No internet connection. Ravine needs to download {s} (~{d} MB) before creating the first Linux computer.",
        .{ spec.display_name, mb },
    ) catch "No internet connection. Ravine needs to download the Ubuntu base image.";
}

fn resolveSpec(cfg: Config) ImageSpec {
    if (!cfg.read_env_overrides) return cfg.spec;
    return overridden(cfg.spec, .{
        .url = sys.getenv("RAVINE_BASE_IMAGE_URL"),
        .mirror_url = sys.getenv("RAVINE_BASE_IMAGE_MIRROR_URL"),
        .sha256 = sys.getenv("RAVINE_BASE_IMAGE_SHA256"),
        .size = sys.getenv("RAVINE_BASE_IMAGE_SIZE"),
    });
}

/// What the `RAVINE_BASE_IMAGE_*` variables hold; null for one not set.
const Overrides = struct {
    url: ?[]const u8 = null,
    mirror_url: ?[]const u8 = null,
    sha256: ?[]const u8 = null,
    size: ?[]const u8 = null,
};

/// `spec` with what `o` gives in its place. Another checksum is another image: the size and the
/// mirror of `spec` are not its own.
fn overridden(given: ImageSpec, o: Overrides) ImageSpec {
    var spec = given;
    if (o.url) |u| {
        if (u.len > 0) spec.primary_url = u;
    }
    if (o.sha256) |h| if (h.len == download.sha256_hex_len) {
        spec.sha256_hex = h;
        if (!std.ascii.eqlIgnoreCase(h, given.sha256_hex)) {
            spec.expected_bytes = 0;
            spec.mirror_url = null;
        }
    };
    if (o.mirror_url) |m| spec.mirror_url = if (m.len > 0) m else null;
    if (o.size) |s| {
        if (std.fmt.parseInt(u64, s, 10)) |sz| {
            if (sz > 0) spec.expected_bytes = sz;
        } else |err| switch (err) {
            error.Overflow, error.InvalidCharacter => {},
        }
    }
    return spec;
}

// ---------------------------------------------------------------------------------------------
// Status JSON (`{base_dir}/status.json`) for app/CLI diagnostics & progress
// ---------------------------------------------------------------------------------------------

const ProgressCtx = struct {
    base_dir: [:0]const u8,
    display_name: []const u8,
    expected_bytes: u64,
    last_reported: u64,
};

fn onDownloadProgress(raw_ctx: ?*anyopaque, downloaded: u64, total: ?u64) void {
    const ptr = raw_ctx orelse return;
    const ctx: *ProgressCtx = @ptrCast(@alignCast(ptr));
    const t = total orelse ctx.expected_bytes;
    // Throttle status writes to every ~2 MiB (or start/completion).
    if (downloaded != 0 and downloaded != t and downloaded < ctx.last_reported + 2 * 1024 * 1024) return;
    ctx.last_reported = downloaded;
    writeStatus(ctx.base_dir, .downloading, downloaded, t, ctx.display_name, downloading_message);
}

fn onConvertProgress(raw_ctx: ?*anyopaque, converted: u64, total: u64) void {
    const ptr = raw_ctx orelse return;
    const ctx: *ProgressCtx = @ptrCast(@alignCast(ptr));
    // Throttle status writes to every ~16 MiB (or start/completion).
    if (converted != 0 and converted != total and converted < ctx.last_reported + 16 * 1024 * 1024) return;
    ctx.last_reported = converted;
    writeStatus(ctx.base_dir, .converting, converted, total, ctx.display_name, converting_message);
}

fn writeStatus(base_dir: [:0]const u8, state: io.image_status.State, downloaded: u64, total: u64, image_name: []const u8, message: []const u8) void {
    var buf: [1024]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    var jw: io.json.Stringify = .{ .writer = &w };
    jw.write(io.image_status.Status{
        .state = state,
        .downloaded_bytes = downloaded,
        .total_bytes = total,
        .image = image_name,
        .message = message,
    }) catch return;
    w.writeByte('\n') catch return;
    switch (state) {
        // Terminal states are written once and kept crash-safe via full atomic flush.
        .ready, .offline, .failed => {
            sys.writeFileAtomic(base_dir, io.image_status.file_name, w.buffered()) catch |err| switch (err) {
                error.WriteFailed, error.NameTooLong => {},
            };
            return;
        },
        // High-frequency progress ticks avoid per-tick F_FULLFSYNC while cleaning up on failure.
        .downloading, .converting, .preparing => {},
    }
    var dst_buf: sys.PathBuf = undefined;
    const dst_path = sys.pathZ(&dst_buf, "{s}/{s}", .{ base_dir, io.image_status.file_name }) catch return;
    var tmp_buf: sys.PathBuf = undefined;
    const tmp_path = sys.pathZ(&tmp_buf, "{s}/{s}.tmp", .{ base_dir, io.image_status.file_name }) catch return;
    const fd = sys.open(tmp_path, .write_create) catch return;
    const wrote = sys.writeAll(fd, w.buffered());
    sys.close(fd);
    wrote catch {
        unlinkQuiet(tmp_path);
        return;
    };
    sys.rename(tmp_path, dst_path) catch |err| switch (err) {
        error.WriteFailed => unlinkQuiet(tmp_path),
    };
}

// ---------------------------------------------------------------------------------------------
// Locking, file helpers, and real POSIX prep helper runner
// ---------------------------------------------------------------------------------------------

fn nonEmptyRegularFile(path: [:0]const u8) bool {
    const info = sys.stat(path) catch return false;
    return switch (info.kind) {
        .file => info.size > 0,
        .directory, .socket, .symlink, .other => false,
    };
}

fn writePrivateFileFlushed(path: [:0]const u8, bytes: []const u8, mode: c.mode_t) Error!void {
    const fd = sys.open(path, .write_create) catch return error.IoFailed;
    defer sys.close(fd);
    sys.writeAll(fd, bytes) catch return error.IoFailed;
    sys.flush(fd) catch return error.IoFailed;
    sys.chmod(path, mode) catch return error.IoFailed;
}

fn cloneOrCopyFile(from: [:0]const u8, to: [:0]const u8) Error!void {
    unlinkQuiet(to);
    sys.cloneOrCopy(&sys.real, from, to, 0o600) catch |err| return switch (err) {
        error.NoSpace => error.NoSpace,
        error.OutOfMemory => error.OutOfMemory,
        error.AlreadyExists, error.IoFailed => error.IoFailed,
    };
}

fn growSparseIfSmaller(path: [:0]const u8, target_bytes: u64) Error!void {
    const info = sys.stat(path) catch return error.IoFailed;
    if (info.size >= target_bytes) return;
    const fd = sys.open(path, .read_write_create) catch return error.IoFailed;
    defer sys.close(fd);
    const sz = std.math.cast(c.off_t, target_bytes) orelse return error.IoFailed;
    while (true) {
        const rc = c.ftruncate(fd, sz);
        if (rc == 0) return;
        switch (c.errno(rc)) {
            .INTR => continue,
            .NOSPC => return error.NoSpace,
            else => return error.IoFailed,
        }
    }
}

fn sendShutdownLine(ctl_sock: [:0]const u8) Error!void {
    const fd = socket.connect(ctl_sock) catch return error.PrepFailed;
    defer sys.close(fd);
    sys.writeAll(fd, "shutdown\n") catch return error.PrepFailed;
    // Wait briefly for reply line (`ok\n`), ignoring EOF if helper exits immediately.
    var pfd = [_]socket.PollFd{.{ .fd = fd, .events = socket.poll_in, .revents = 0 }};
    _ = socket.pollMany(&pfd, 2000) catch return;
    if (pfd[0].revents != 0) {
        var reply: [128]u8 = undefined;
        _ = sys.readSome(fd, &reply) catch return;
    }
}

const converted_prefix = "rootfs-";
const converted_suffix = ".raw";

/// The file that the converted image is in until it is prepared, named by the checksum of the
/// image it was made from: another image's is never taken for it.
fn convertedName(digest: *const [32]u8) [converted_prefix.len + download.sha256_hex_len + converted_suffix.len]u8 {
    return (converted_prefix ++ std.fmt.bytesToHex(digest, .lower) ++ converted_suffix).*;
}

/// Removes every converted image in `base_dir`, whatever it was made from: `rootfs.raw` is one
/// whose image nothing says.
fn removeConverted(gpa: std.mem.Allocator, base_dir: [:0]const u8) void {
    const names = sys.listDir(gpa, base_dir) catch return;
    defer sys.freeNames(gpa, names);
    for (names) |name| {
        const hex_len = name.len -| (converted_prefix.len + converted_suffix.len);
        const named = hex_len == download.sha256_hex_len and std.mem.startsWith(u8, name, converted_prefix) and std.mem.endsWith(u8, name, converted_suffix);
        if (!named and !std.mem.eql(u8, name, "rootfs.raw")) continue;
        var buf: sys.PathBuf = undefined;
        unlinkQuiet(pathIn(&buf, base_dir, name) catch continue);
    }
}

fn cleanupTransientFiles(gpa: std.mem.Allocator, base_dir: [:0]const u8) void {
    var buf: sys.PathBuf = undefined;
    // A path too long to name is one nothing was made at.
    if (pathIn(&buf, base_dir, "prep.tmp")) |p| removeTmp(gpa, p) else |err| switch (err) {
        error.IoFailed => {},
    }
    removeConverted(gpa, base_dir);
    for ([_][]const u8{ "rootfs.raw.part", "ubuntu.img", "ubuntu.img.part", "prep.log", "status.json.tmp" }) |name| {
        unlinkQuiet(pathIn(&buf, base_dir, name) catch continue);
    }
}

fn unlinkQuiet(path: [:0]const u8) void {
    sys.unlink(path) catch |err| switch (err) {
        error.WriteFailed => {},
    };
}

fn isStopped(stopping: ?*const std.atomic.Value(bool)) bool {
    const flag = stopping orelse return false;
    return flag.load(.acquire);
}

fn deadlinePassed(d: ?socket.Deadline) bool {
    const dl = d orelse return true;
    return dl.expired();
}

/// Real `ravine-helper` prep-mode spawner using `io.proc`.
const PosixPrepRunner = struct {
    pid: proc.Pid = -1,
    reaped: bool = false,
    last_status: ChildStatus = .running,

    fn runner(self: *PosixPrepRunner) PrepRunner {
        return .{ .ctx = self, .spawn_fn = doSpawn };
    }

    fn doSpawn(ctx: *anyopaque, launch: PrepLaunch) Error!PrepChild {
        const self: *PosixPrepRunner = @ptrCast(@alignCast(ctx));
        var argv: proc.Argv(20, 8 * 1024) = .{};

        var cpus_buf: [12]u8 = undefined;
        const cpus_str = std.fmt.bufPrint(&cpus_buf, "{d}", .{launch.cpus}) catch return error.PrepFailed;
        var mem_buf: [16]u8 = undefined;
        const mem_str = std.fmt.bufPrint(&mem_buf, "{d}", .{launch.mem_mib}) catch return error.PrepFailed;

        const base_args = [_][]const u8{
            launch.helper_bin,
            "--kernel",
            launch.kernel_path,
            "--cmdline",
            prep_cmdline,
            "--disk",
            launch.disk_path,
            "--seed",
            launch.seed_path,
            "--ssh-sock",
            launch.ssh_sock,
            "--ctl-sock",
            launch.ctl_sock,
            "--cpus",
            cpus_str,
            "--mem",
            mem_str,
        };
        for (base_args) |arg| argv.push(arg) catch return error.PrepFailed;
        if (launch.libkrun_path.len > 0) {
            argv.push("--libkrun") catch return error.PrepFailed;
            argv.push(launch.libkrun_path) catch return error.PrepFailed;
        }
        var helper_path_buf: sys.PathBuf = undefined;
        const helper_path = sys.pathZ(&helper_path_buf, "{s}", .{launch.helper_bin}) catch return error.PrepFailed;

        var log_fd: ?sys.Fd = null;
        if (launch.log_path.len > 0) {
            if (sys.open(launch.log_path, .write_create)) |fd| {
                log_fd = fd;
            } else |err| switch (err) {
                error.OpenFailed, error.AccessDenied, error.NameTooLong, error.NotFound, error.AlreadyExists => {},
            }
        }
        defer if (log_fd) |fd| sys.close(fd);
        const out_stdio: proc.Stdio = if (log_fd) |fd| .{ .fd = fd } else .dev_null;

        const pid = proc.spawn(.{
            .path = helper_path,
            .argv = argv.ptr(),
            .env = &proc.clean_env,
            .stdin = .dev_null,
            .stdout = out_stdio,
            .stderr = out_stdio,
        }) catch return error.PrepFailed;
        self.pid = pid;
        self.reaped = false;
        self.last_status = .running;
        return .{ .ctx = self, .poll_fn = doPoll, .kill_and_wait_fn = doKillAndWait };
    }

    fn doPoll(ctx: *anyopaque) ChildStatus {
        const self: *PosixPrepRunner = @ptrCast(@alignCast(ctx));
        if (self.reaped) return self.last_status;
        const ended = proc.tryWait(self.pid) orelse return .running;
        self.reaped = true;
        self.last_status = switch (ended) {
            .exited => |code| if (code == 0) .exited_ok else .exited_failed,
            .signalled, .gone => .exited_failed,
        };
        return self.last_status;
    }

    fn doKillAndWait(ctx: *anyopaque) void {
        const self: *PosixPrepRunner = @ptrCast(@alignCast(ctx));
        if (self.reaped or self.pid <= 0) return;
        _ = c.kill(self.pid, c.SIG.KILL);
        _ = proc.wait(self.pid);
        self.reaped = true;
        self.last_status = .exited_failed;
    }
};

// ---------------------------------------------------------------------------------------------
// Tests (covering every row of the BaseImagePrep.tla Zig mapping table)
// ---------------------------------------------------------------------------------------------

pub const test_fixtures = if (builtin.is_test) struct {
    pub const FakePrep = FakePrepHelper;
    pub const LocalHttp = LocalHttpFixture;
    pub const makeExt4 = makeSyntheticExt4;
    pub const wrapQcow2 = wrapInGptQcow2;
    pub const sha256 = sha256Hex;
} else struct {};

const testing = std.testing;
const ext4_image = storage.image;

/// Fake prep helper running in a background thread: verifies `seed.iso` exists, serves an SSH
/// Ed25519 KEX handshake on `ssh.sock`, waits for `shutdown\n` on `ctl.sock`, and exits cleanly
/// (or simulates a crash when `crash_early` is true).
const FakePrepHelper = struct {
    gpa: std.mem.Allocator,
    crash_early: bool = false,
    /// The seed the last prep boot was given, kept when `keep_seed` is set; the test frees it.
    keep_seed: bool = false,
    seed: ?[]u8 = null,
    spawns: std.atomic.Value(u32) = .init(0),
    host_key: ssh.hostkey.Key = ssh.hostkey.key_prefix.* ++ @as([32]u8, @splat(0x7b)),
    state: std.atomic.Value(u8) = .init(0), // 0 = running, 1 = ok, 2 = failed
    stop_flag: std.atomic.Value(bool) = .init(false),
    wake: ?sys.Wake = null,
    thread: ?std.Thread = null,
    ssh_sock_buf: sys.PathBuf = undefined,
    ssh_sock_len: usize = 0,
    ctl_sock_buf: sys.PathBuf = undefined,
    ctl_sock_len: usize = 0,

    pub fn runner(self: *FakePrepHelper) PrepRunner {
        return .{ .ctx = self, .spawn_fn = doSpawn };
    }

    fn doSpawn(ctx: *anyopaque, launch: PrepLaunch) Error!PrepChild {
        const self: *FakePrepHelper = @ptrCast(@alignCast(ctx));
        _ = self.spawns.fetchAdd(1, .acq_rel);
        // Verify seed.iso and disk.raw were staged by base_image.zig.
        if (!nonEmptyRegularFile(launch.seed_path)) return error.PrepFailed;
        if (!nonEmptyRegularFile(launch.disk_path)) return error.PrepFailed;
        if (self.keep_seed) {
            if (self.seed) |old| self.gpa.free(old);
            self.seed = sys.readFileAlloc(self.gpa, launch.seed_path, 1 << 20) catch return error.PrepFailed;
        }
        @memcpy(self.ssh_sock_buf[0..launch.ssh_sock.len], launch.ssh_sock);
        self.ssh_sock_buf[launch.ssh_sock.len] = 0;
        self.ssh_sock_len = launch.ssh_sock.len;
        @memcpy(self.ctl_sock_buf[0..launch.ctl_sock.len], launch.ctl_sock);
        self.ctl_sock_buf[launch.ctl_sock.len] = 0;
        self.ctl_sock_len = launch.ctl_sock.len;
        self.state.store(0, .release);
        self.stop_flag.store(false, .release);
        if (self.wake) |*w| {
            w.deinit();
            self.wake = null;
        }
        self.wake = sys.Wake.init() catch return error.PrepFailed;
        self.thread = std.Thread.spawn(.{}, threadMain, .{self}) catch {
            if (self.wake) |*w| {
                w.deinit();
                self.wake = null;
            }
            return error.PrepFailed;
        };
        return .{ .ctx = self, .poll_fn = doPoll, .kill_and_wait_fn = doKillAndWait };
    }

    fn joinAndCloseWake(self: *FakePrepHelper) void {
        if (self.thread) |th| {
            th.join();
            self.thread = null;
        }
        if (self.wake) |*w| {
            w.deinit();
            self.wake = null;
        }
    }

    fn doPoll(ctx: *anyopaque) ChildStatus {
        const self: *FakePrepHelper = @ptrCast(@alignCast(ctx));
        return switch (self.state.load(.acquire)) {
            0 => .running,
            1 => blk: {
                self.joinAndCloseWake();
                break :blk .exited_ok;
            },
            else => blk: {
                self.joinAndCloseWake();
                break :blk .exited_failed;
            },
        };
    }

    fn doKillAndWait(ctx: *anyopaque) void {
        const self: *FakePrepHelper = @ptrCast(@alignCast(ctx));
        self.stop_flag.store(true, .release);
        if (self.wake) |*w| w.signal();
        self.joinAndCloseWake();
        self.state.store(2, .release);
    }

    fn threadMain(self: *FakePrepHelper) void {
        if (self.crash_early) {
            self.state.store(2, .release);
            return;
        }
        const ssh_path: [:0]const u8 = self.ssh_sock_buf[0..self.ssh_sock_len :0];
        const ctl_path: [:0]const u8 = self.ctl_sock_buf[0..self.ctl_sock_len :0];

        const ssh_l = socket.listen(ssh_path) catch {
            self.state.store(2, .release);
            return;
        };
        defer sys.close(ssh_l);
        const ctl_l = socket.listen(ctl_path) catch {
            self.state.store(2, .release);
            return;
        };
        defer sys.close(ctl_l);

        const wake_fd: sys.Fd = if (self.wake) |w| w.read_fd else -1;
        // Serve SSH KEX peeks on `ssh_l` and wait for `shutdown\n` on `ctl_l`.
        while (!self.stop_flag.load(.acquire)) {
            var pfds = [_]socket.PollFd{
                .{ .fd = ssh_l, .events = socket.poll_in, .revents = 0 },
                .{ .fd = ctl_l, .events = socket.poll_in, .revents = 0 },
                .{ .fd = wake_fd, .events = socket.poll_in, .revents = 0 },
            };
            const ready = socket.pollMany(&pfds, 1000) catch break;
            if (ready == 0) continue;
            if ((pfds[2].revents & socket.poll_in) != 0) {
                if (self.wake) |*w| w.drain();
                continue;
            }
            if ((pfds[0].revents & socket.poll_in) != 0) {
                const cfd = c.accept(ssh_l, null, null);
                if (cfd >= 0) {
                    defer sys.close(cfd);
                    serveFakeSshKex(self.gpa, cfd, &self.host_key);
                }
            }
            if ((pfds[1].revents & socket.poll_in) != 0) {
                const cfd = c.accept(ctl_l, null, null);
                if (cfd >= 0) {
                    defer sys.close(cfd);
                    var buf: [64]u8 = undefined;
                    const n = sys.readSome(cfd, &buf) catch continue;
                    if (std.mem.startsWith(u8, buf[0..n], "shutdown")) {
                        sys.writeAll(cfd, "ok\n") catch |err| switch (err) {
                            error.WriteFailed => {},
                        };
                        self.state.store(1, .release);
                        return;
                    }
                }
            }
        }
        self.state.store(2, .release);
    }
};

fn serveFakeSshKex(gpa: std.mem.Allocator, fd: sys.Fd, host_key: *const ssh.hostkey.Key) void {
    sys.writeAll(fd, "SSH-2.0-OpenSSH_9.9\r\n") catch return;
    // Build minimal KEXINIT offering curve25519-sha256 + ssh-ed25519.
    const lists = [_][]const u8{ "curve25519-sha256", "ssh-ed25519", "none", "none", "none", "none", "none", "none", "", "" };
    var kex_len: usize = 1 + 16 + 1 + 4;
    for (lists) |l| kex_len += 4 + l.len;
    const kex_payload = gpa.alloc(u8, kex_len) catch return;
    defer gpa.free(kex_payload);
    @memset(kex_payload, 0);
    kex_payload[0] = 20; // SSH_MSG_KEXINIT
    var at: usize = 17;
    for (lists) |l| {
        std.mem.writeInt(u32, kex_payload[at..][0..4], @intCast(l.len), .big);
        @memcpy(kex_payload[at + 4 ..][0..l.len], l);
        at += 4 + l.len;
    }
    sendFakeSshPacket(gpa, fd, kex_payload);

    // Build SSH_MSG_KEX_ECDH_REPLY carrying `host_key`.
    var reply_payload: [1 + 4 + ssh.hostkey.key_len + 8]u8 = @splat(0);
    reply_payload[0] = 31;
    std.mem.writeInt(u32, reply_payload[1..5], ssh.hostkey.key_len, .big);
    @memcpy(reply_payload[5..][0..ssh.hostkey.key_len], host_key);
    sendFakeSshPacket(gpa, fd, &reply_payload);

    // Drain client banner/KEXINIT/ECDH_INIT until client closes after reading host key, so macOS
    // does not emit ECONNRESET on close while unread client bytes sit in the receive buffer.
    const deadline = socket.Deadline.afterMs(1000) catch null;
    while (!deadlinePassed(deadline)) {
        var pfd = [_]socket.PollFd{.{ .fd = fd, .events = socket.poll_in, .revents = 0 }};
        const ready = socket.pollMany(&pfd, 100) catch return;
        if (ready == 0) continue;
        var drain: [512]u8 = undefined;
        const n = sys.readSome(fd, &drain) catch return;
        if (n == 0) return;
    }
}

fn sendFakeSshPacket(gpa: std.mem.Allocator, fd: sys.Fd, payload: []const u8) void {
    var pad: usize = 8 - (5 + payload.len) % 8;
    if (pad < 4) pad += 8;
    const len = 1 + payload.len + pad;
    const pkt = gpa.alloc(u8, 4 + len) catch return;
    defer gpa.free(pkt);
    @memset(pkt, 0);
    std.mem.writeInt(u32, pkt[0..4], @intCast(len), .big);
    pkt[4] = @intCast(pad);
    @memcpy(pkt[5..][0..payload.len], payload);
    sys.writeAll(fd, pkt) catch return;
}

/// Minimal synthetic whole-disk ext4 image for tests (with `/etc/fstab` and `/etc/cloud/cloud-init.disabled`).
fn makeSyntheticExt4(gpa: std.mem.Allocator) ![]u8 {
    const img = try gpa.alloc(u8, 48 * ext4_image.block_size);
    errdefer gpa.free(img);
    try ext4_image.format(img, true);

    // /etc (inode 11, block 25)
    ext4_image.setInodeUsed(img, 11, true);
    ext4_image.setBlockUsed(img, 25, true);
    ext4_image.writeInode(img, 11, 0x41ED, ext4_image.block_size, 2, 25, 1, 1);
    initDir(img, 25, 11, 2);
    appendDir(img, ext4_image.root_block, 11, 2, "etc");

    // /etc/fstab (inode 12, block 26)
    const fstab = "LABEL=cloudimg-rootfs / ext4 defaults 0 1\nLABEL=BOOT /boot ext4 defaults 0 2\n";
    ext4_image.setInodeUsed(img, 12, true);
    ext4_image.setBlockUsed(img, 26, true);
    @memcpy(img[26 * ext4_image.block_size ..][0..fstab.len], fstab);
    ext4_image.writeInode(img, 12, 0x81A4, fstab.len, 1, 26, 1, 1);
    appendDir(img, 25, 12, 1, "fstab");

    // /etc/cloud (inode 13, block 27) & /etc/cloud/cloud-init.disabled (inode 14, block 28)
    ext4_image.setInodeUsed(img, 13, true);
    ext4_image.setBlockUsed(img, 27, true);
    ext4_image.writeInode(img, 13, 0x41ED, ext4_image.block_size, 2, 27, 1, 1);
    initDir(img, 27, 13, 11);
    appendDir(img, 25, 13, 2, "cloud");

    ext4_image.setInodeUsed(img, 14, true);
    ext4_image.setBlockUsed(img, 28, true);
    ext4_image.writeInode(img, 14, 0x81A4, 0, 1, 28, 1, 1);
    appendDir(img, 27, 14, 1, "cloud-init.disabled");

    return img;
}

fn initDir(img: []u8, blk_num: u64, self_ino: u32, parent_ino: u32) void {
    const b = img[@intCast(blk_num * ext4_image.block_size)..][0..ext4_image.block_size];
    @memset(b, 0);
    std.mem.writeInt(u32, b[0..4], self_ino, .little);
    std.mem.writeInt(u16, b[4..6], 12, .little);
    b[6] = 1;
    b[7] = 2;
    b[8] = '.';
    std.mem.writeInt(u32, b[12..16], parent_ino, .little);
    std.mem.writeInt(u16, b[16..18], ext4_image.block_size - 12, .little);
    b[18] = 2;
    b[19] = 2;
    b[20] = '.';
    b[21] = '.';
}

fn appendDir(img: []u8, dir_blk: u64, ino: u32, ftype: u8, name: []const u8) void {
    const b = img[@intCast(dir_blk * ext4_image.block_size)..][0..ext4_image.block_size];
    var off: usize = 0;
    while (off < ext4_image.block_size) {
        const rec = std.mem.readInt(u16, b[off + 4 ..][0..2], .little);
        const nl = b[off + 6];
        const actual = ((8 + @as(usize, nl) + 3) / 4) * 4;
        const need = ((8 + name.len + 3) / 4) * 4;
        if (off + rec == ext4_image.block_size and rec >= actual + need) {
            std.mem.writeInt(u16, b[off + 4 ..][0..2], @intCast(actual), .little);
            const next_off = off + actual;
            std.mem.writeInt(u32, b[next_off..][0..4], ino, .little);
            std.mem.writeInt(u16, b[next_off + 4 ..][0..2], @intCast(ext4_image.block_size - next_off), .little);
            b[next_off + 6] = @intCast(name.len);
            b[next_off + 7] = ftype;
            @memcpy(b[next_off + 8 ..][0..name.len], name);
            return;
        }
        off += rec;
    }
}

fn wrapInGptQcow2(gpa: std.mem.Allocator, rootfs_bytes: []const u8) ![]u8 {
    // Build raw GPT disk.
    const root_lba: u64 = 128;
    const root_sectors: u64 = rootfs_bytes.len / 512;
    const raw = try gpa.alloc(u8, @intCast((root_lba + root_sectors + 16) * 512));
    defer gpa.free(raw);
    @memset(raw, 0);
    raw[510] = 0x55;
    raw[511] = 0xAA;
    @memcpy(raw[512..520], "EFI PART");
    std.mem.writeInt(u64, raw[512 + 72 ..][0..8], 2, .little);
    std.mem.writeInt(u32, raw[512 + 80 ..][0..4], 2, .little);
    std.mem.writeInt(u32, raw[512 + 84 ..][0..4], 128, .little);
    const e0 = raw[2 * 512 ..][0..128];
    e0[0] = 0x22;
    std.mem.writeInt(u64, e0[32..40], root_lba, .little);
    std.mem.writeInt(u64, e0[40..48], root_lba + root_sectors - 1, .little);
    const label = storage.diskprep.default_rootfs_label;
    for (label, 0..) |ch, i| std.mem.writeInt(u16, e0[56 + i * 2 ..][0..2], ch, .little);
    @memcpy(raw[@intCast(root_lba * 512)..][0..rootfs_bytes.len], rootfs_bytes);

    // Wrap into simple qcow2 v3 (64 KiB clusters, uncompressed).
    const cs: usize = 65536;
    const nclusters = (raw.len + cs - 1) / cs;
    const qcow = try gpa.alloc(u8, (3 + nclusters) * cs);
    @memset(qcow, 0);
    @memcpy(qcow[0..4], "QFI\xfb");
    std.mem.writeInt(u32, qcow[4..8], 3, .big);
    std.mem.writeInt(u32, qcow[20..24], 16, .big);
    std.mem.writeInt(u64, qcow[24..32], raw.len, .big);
    std.mem.writeInt(u32, qcow[36..40], 1, .big);
    std.mem.writeInt(u64, qcow[40..48], cs, .big);
    std.mem.writeInt(u32, qcow[100..104], 104, .big);
    std.mem.writeInt(u64, qcow[cs..][0..8], cs * 2, .big);
    for (0..nclusters) |ci| {
        const data_off = (3 + ci) * cs;
        std.mem.writeInt(u64, qcow[cs * 2 + ci * 8 ..][0..8], data_off, .big);
        const s = ci * cs;
        const e = @min(s + cs, raw.len);
        @memcpy(qcow[data_off..][0 .. e - s], raw[s..e]);
    }
    return qcow;
}

const LocalHttpFixture = struct {
    listen_fd: sys.Fd,
    port: u16,
    body: []const u8,
    hits: std.atomic.Value(u32) = .init(0),
    /// Called for each request before it is answered: the download waits meanwhile.
    asked: ?*const fn () void = null,
    stop: std.atomic.Value(bool) = .init(false),
    wake: sys.Wake = undefined,
    thread: ?std.Thread = null,

    pub fn start(body: []const u8) !*LocalHttpFixture {
        const self = try testing.allocator.create(LocalHttpFixture);
        errdefer testing.allocator.destroy(self);
        const fd = c.socket(c.AF.INET, c.SOCK.STREAM, 0);
        if (fd < 0) return error.TestUnexpectedResult;
        errdefer _ = c.close(fd);
        var one: c_int = 1;
        _ = c.setsockopt(fd, c.SOL.SOCKET, c.SO.REUSEADDR, @ptrCast(&one), @sizeOf(c_int));
        var addr: c.sockaddr.in = .{
            .family = c.AF.INET,
            .port = 0,
            .addr = std.mem.nativeToBig(u32, 0x7F000001),
            .zero = @splat(0),
        };
        if (c.bind(fd, @ptrCast(&addr), @sizeOf(c.sockaddr.in)) != 0) return error.TestUnexpectedResult;
        if (c.listen(fd, 8) != 0) return error.TestUnexpectedResult;
        var bound: c.sockaddr.in = undefined;
        var blen: c.socklen_t = @sizeOf(c.sockaddr.in);
        if (c.getsockname(fd, @ptrCast(&bound), &blen) != 0) return error.TestUnexpectedResult;
        var wake = try sys.Wake.init();
        errdefer wake.deinit();
        self.* = .{ .listen_fd = fd, .port = std.mem.bigToNative(u16, bound.port), .body = body, .wake = wake };
        self.thread = try std.Thread.spawn(.{}, run, .{self});
        return self;
    }

    pub fn deinit(self: *LocalHttpFixture) void {
        self.stop.store(true, .release);
        self.wake.signal();
        if (self.thread) |th| th.join();
        _ = c.shutdown(self.listen_fd, c.SHUT.RDWR);
        _ = c.close(self.listen_fd);
        self.wake.deinit();
        testing.allocator.destroy(self);
    }

    fn run(self: *LocalHttpFixture) void {
        while (!self.stop.load(.acquire)) {
            var pfd = [_]socket.PollFd{
                .{ .fd = self.listen_fd, .events = socket.poll_in, .revents = 0 },
                .{ .fd = self.wake.read_fd, .events = socket.poll_in, .revents = 0 },
            };
            const ready = socket.pollMany(&pfd, 1000) catch break;
            if (ready == 0) continue;
            if ((pfd[1].revents & socket.poll_in) != 0) self.wake.drain();
            if (self.stop.load(.acquire)) break;
            if ((pfd[0].revents & socket.poll_in) == 0) continue;
            const cfd = c.accept(self.listen_fd, null, null);
            if (cfd < 0) continue;
            defer _ = c.close(cfd);
            var req: [2048]u8 = undefined;
            _ = c.read(cfd, &req, req.len);
            _ = self.hits.fetchAdd(1, .acq_rel);
            if (self.asked) |f| f();
            var hdr: [256]u8 = undefined;
            const h = std.fmt.bufPrint(&hdr, "HTTP/1.1 200 OK\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{self.body.len}) catch continue;
            sys.writeAll(cfd, h) catch |err| switch (err) {
                error.WriteFailed => continue,
            };
            sys.writeAll(cfd, self.body) catch |err| switch (err) {
                error.WriteFailed => continue,
            };
        }
    }
};

fn sha256Hex(bytes: []const u8) [download.sha256_hex_len]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}

/// The real machine, with what puts a prepared disk in place written down in order: each file
/// renamed, by the name it gets, the folder flushed, and the prepared disk flushed.
const PublishRecorder = struct {
    dir: [:0]const u8,
    vtable: sys.Sys.VTable,
    buf: [256]u8 = undefined,
    len: usize = 0,

    fn init(dir: [:0]const u8) PublishRecorder {
        var vtable = sys.real.vtable.*;
        vtable.flush = flush;
        vtable.flushDir = flushDir;
        vtable.rename = rename;
        return .{ .dir = dir, .vtable = vtable };
    }

    fn ops(self: *PublishRecorder) sys.Sys {
        return .{ .ctx = self, .vtable = &self.vtable };
    }

    fn steps(self: *const PublishRecorder) []const u8 {
        return self.buf[0..self.len];
    }

    fn note(ctx: *anyopaque, step: []const u8) void {
        const self: *PublishRecorder = @ptrCast(@alignCast(ctx));
        const line = std.fmt.bufPrint(self.buf[self.len..], "{s}\n", .{step}) catch "";
        self.len += line.len;
    }

    fn flush(ctx: *anyopaque, fd: sys.Fd) sys.WriteError!void {
        const self: *PublishRecorder = @ptrCast(@alignCast(ctx));
        var buf: sys.PathBuf = undefined;
        const disk = sys.pathZ(&buf, "{s}/prep.tmp/disk.raw", .{self.dir}) catch return error.WriteFailed;
        const at = sys.stat(disk) catch return error.WriteFailed;
        const flushed = sys.fstat(fd) catch return error.WriteFailed;
        note(ctx, if (flushed.sameFile(at)) "flush the prepared disk" else "flush another file");
        return sys.flush(fd);
    }

    fn flushDir(ctx: *anyopaque, path: [:0]const u8) sys.WriteError!void {
        note(ctx, "flush the folder");
        return sys.flushDir(path);
    }

    fn rename(ctx: *anyopaque, from: [:0]const u8, to: [:0]const u8) sys.WriteError!void {
        note(ctx, std.fs.path.basename(to));
        return sys.rename(from, to);
    }
};

test "ensureReady downloads, converts, preps offline, publishes keys before disk, and serializes concurrent callers" {
    const gpa = testing.allocator;
    const ext4_bytes = try makeSyntheticExt4(gpa);
    defer gpa.free(ext4_bytes);
    const qcow2_bytes = try wrapInGptQcow2(gpa, ext4_bytes);
    defer gpa.free(qcow2_bytes);
    const qcow_hex = sha256Hex(qcow2_bytes);

    const srv = try LocalHttpFixture.start(qcow2_bytes);
    defer srv.deinit();
    var url_buf: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/ubuntu.img", .{srv.port});

    var rnd: [8]u8 = undefined;
    try sys.randomBytes(&rnd);
    var dir_buf: sys.PathBuf = undefined;
    const dir = try sys.pathZ(&dir_buf, "/tmp/ravine-bi-{x}", .{std.mem.readInt(u64, &rnd, .little)});
    try sys.mkdirExclusive(dir);
    defer sys.removeTreeQuiet(gpa, dir, 5);

    var disk_buf: sys.PathBuf = undefined;
    const disk_path = try sys.pathZ(&disk_buf, "{s}/disk.raw", .{dir});

    // Plant a stale `prep.tmp/stale` to prove `BeginAcquire` wipes crash leftovers.
    var stale_dir_buf: sys.PathBuf = undefined;
    const stale_dir = try sys.pathZ(&stale_dir_buf, "{s}/prep.tmp", .{dir});
    try sys.mkdirPrivate(stale_dir);
    var stale_file_buf: sys.PathBuf = undefined;
    const stale_file = try sys.pathZ(&stale_file_buf, "{s}/stale", .{stale_dir});
    {
        const sfd = try sys.open(stale_file, .write_create);
        defer sys.close(sfd);
        try sys.writeAll(sfd, "leftover");
    }

    var fake: FakePrepHelper = .{ .gpa = gpa };
    var recorder: PublishRecorder = .init(dir);
    const recorded = recorder.ops();
    const cfg: Config = .{
        .s = &recorded,
        .base_disk_path = disk_path,
        .helper_bin = "/fake/ravine-helper",
        .kernel_path = "/fake/Image",
        .spec = .{
            .primary_url = url,
            .mirror_url = null,
            .sha256_hex = &qcow_hex,
            .expected_bytes = qcow2_bytes.len,
            .prepared_disk_bytes = ext4_bytes.len,
            .allow_http_loopback = true,
        },
        .read_env_overrides = false,
        .prep_timeout_ms = 10_000,
        .shutdown_timeout_ms = 5_000,
        .poll_ms = 2,
        .prep_runner = fake.runner(),
    };

    // Launch two concurrent callers (`MutualExclusion` + `AlreadyReady`).
    const Worker = struct {
        cfg: Config,
        err: ?Error = null,
        fn run(w: *@This()) void {
            ensureReady(testing.allocator, w.cfg) catch |e| {
                w.err = e;
            };
        }
    };
    var w1: Worker = .{ .cfg = cfg };
    var w2: Worker = .{ .cfg = cfg };
    const t1 = try std.Thread.spawn(.{}, Worker.run, .{&w1});
    const t2 = try std.Thread.spawn(.{}, Worker.run, .{&w2});
    t1.join();
    t2.join();
    try testing.expectEqual(@as(?Error, null), w1.err);
    try testing.expectEqual(@as(?Error, null), w2.err);

    // Downloaded once, prepped once (`PublishedDiskImmutable`).
    try testing.expectEqual(@as(u32, 1), srv.hits.load(.acquire));
    try testing.expectEqual(@as(u32, 1), fake.spawns.load(.acquire));

    // The disk and its keys are durable before the disk has its name, which comes last.
    try testing.expectEqualStrings(
        \\flush the prepared disk
        \\id_ed25519
        \\id_ed25519.pub
        \\ssh_host_ed25519_key.pub
        \\flush the folder
        \\disk.raw
        \\flush the folder
        \\
    , recorder.steps());

    // Verify disk.raw, id_ed25519, user_ca, user_ca.pub, ssh_host_ed25519_key.pub and status.json are all published.
    try testing.expect(nonEmptyRegularFile(disk_path));
    var priv_buf: sys.PathBuf = undefined;
    try testing.expect(nonEmptyRegularFile(try sys.pathZ(&priv_buf, "{s}/id_ed25519", .{dir})));
    var ca_priv_buf: sys.PathBuf = undefined;
    const ca_priv_path = try sys.pathZ(&ca_priv_buf, "{s}/{s}", .{ dir, ssh.cert.ca_private_name });
    try testing.expect(nonEmptyRegularFile(ca_priv_path));
    try testing.expectEqual(@as(u32, 0o600), (try sys.stat(ca_priv_path)).mode & 0o777);
    var ca_pub_buf: sys.PathBuf = undefined;
    const ca_pub_path = try sys.pathZ(&ca_pub_buf, "{s}/{s}", .{ dir, ssh.cert.ca_public_name });
    try testing.expect(nonEmptyRegularFile(ca_pub_path));
    var host_buf: sys.PathBuf = undefined;
    const host_pub_path = try sys.pathZ(&host_buf, "{s}/ssh_host_ed25519_key.pub", .{dir});
    const host_pub = try sys.readFileAlloc(gpa, host_pub_path, 4096);
    defer gpa.free(host_pub);
    try testing.expect(std.mem.startsWith(u8, host_pub, "ssh-ed25519 "));

    // Verify transient files (`prep.tmp`, the converted image, `ubuntu.img`) were cleaned up.
    const names = try sys.listDir(gpa, dir);
    defer sys.freeNames(gpa, names);
    for (names) |name| try testing.expect(!std.mem.startsWith(u8, name, "rootfs"));
    try testing.expect(!nonEmptyRegularFile(try sys.pathZ(&priv_buf, "{s}/ubuntu.img", .{dir})));

    // Calling ensureReady again is an instant no-op that never re-runs download or prep.
    try ensureReady(gpa, cfg);
    try testing.expectEqual(@as(u32, 1), srv.hits.load(.acquire));
    try testing.expectEqual(@as(u32, 1), fake.spawns.load(.acquire));
}

test "helper crash aborts prep without publishing disk.raw, and retry recovers from durable rootfs.raw" {
    const gpa = testing.allocator;
    const ext4_bytes = try makeSyntheticExt4(gpa);
    defer gpa.free(ext4_bytes);
    const qcow2_bytes = try wrapInGptQcow2(gpa, ext4_bytes);
    defer gpa.free(qcow2_bytes);
    const qcow_hex = sha256Hex(qcow2_bytes);

    const srv = try LocalHttpFixture.start(qcow2_bytes);
    defer srv.deinit();
    var url_buf: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/ubuntu.img", .{srv.port});

    var rnd: [8]u8 = undefined;
    try sys.randomBytes(&rnd);
    var dir_buf: sys.PathBuf = undefined;
    const dir = try sys.pathZ(&dir_buf, "/tmp/ravine-bi-crash-{x}", .{std.mem.readInt(u64, &rnd, .little)});
    try sys.mkdirExclusive(dir);
    defer sys.removeTreeQuiet(gpa, dir, 5);

    var disk_buf: sys.PathBuf = undefined;
    const disk_path = try sys.pathZ(&disk_buf, "{s}/disk.raw", .{dir});

    // Attempt 1: prep helper crashes immediately -> returns PrepFailed, disk.raw NOT published,
    // the converted image kept durable for recovery!
    var crashing: FakePrepHelper = .{ .gpa = gpa, .crash_early = true };
    const cfg_crash: Config = .{
        .base_disk_path = disk_path,
        .helper_bin = "/fake/ravine-helper",
        .kernel_path = "/fake/Image",
        .spec = .{
            .primary_url = url,
            .mirror_url = null,
            .sha256_hex = &qcow_hex,
            .expected_bytes = qcow2_bytes.len,
            .prepared_disk_bytes = ext4_bytes.len,
            .allow_http_loopback = true,
        },
        .read_env_overrides = false,
        .prep_timeout_ms = 5_000,
        .shutdown_timeout_ms = 2_000,
        .poll_ms = 2,
        .prep_runner = crashing.runner(),
    };
    try testing.expectError(error.PrepFailed, ensureReady(gpa, cfg_crash));
    try testing.expect(!nonEmptyRegularFile(disk_path));
    try testing.expectEqual(@as(u32, 1), srv.hits.load(.acquire));

    // Attempt 2: healthy helper succeeds WITHOUT re-downloading (`srv.hits` stays 1!).
    var healthy: FakePrepHelper = .{ .gpa = gpa, .crash_early = false };
    var cfg_ok = cfg_crash;
    cfg_ok.prep_runner = healthy.runner();
    try ensureReady(gpa, cfg_ok);
    try testing.expect(nonEmptyRegularFile(disk_path));
    try testing.expectEqual(@as(u32, 1), srv.hits.load(.acquire));
}

test "an image prepared again signs in the key the machine has and the keys of the machines let in, and a list that does not read prepares none" {
    const gpa = testing.allocator;
    const ext4_bytes = try makeSyntheticExt4(gpa);
    defer gpa.free(ext4_bytes);
    const qcow2_bytes = try wrapInGptQcow2(gpa, ext4_bytes);
    defer gpa.free(qcow2_bytes);
    const qcow_hex = sha256Hex(qcow2_bytes);

    const srv = try LocalHttpFixture.start(qcow2_bytes);
    defer srv.deinit();
    var url_buf: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/ubuntu.img", .{srv.port});

    var rnd: [8]u8 = undefined;
    try sys.randomBytes(&rnd);
    var dir_buf: sys.PathBuf = undefined;
    const dir = try sys.pathZ(&dir_buf, "/tmp/ravine-bi-keys-{x}", .{std.mem.readInt(u64, &rnd, .little)});
    try sys.mkdirExclusive(dir);
    defer sys.removeTreeQuiet(gpa, dir, 5);
    var disk_buf: sys.PathBuf = undefined;
    const disk_path = try sys.pathZ(&disk_buf, "{s}/disk.raw", .{dir});

    // The machine made its key and user CA before any image was prepared, and let another machine's in.
    var own_buf: [ssh.clients.line_len]u8 = undefined;
    const own = try ssh.clients.ensureIdentity(gpa, dir, &own_buf);
    var private_buf: sys.PathBuf = undefined;
    const private_path = try sys.pathZ(&private_buf, "{s}/{s}", .{ dir, ssh.clients.identity_name });
    const private_before = try sys.readFileAlloc(gpa, private_path, 4096);
    defer gpa.free(private_before);
    var existing_ca = try ssh.cert.ensureCaInBaseLocked(gpa, dir);
    defer existing_ca.deinit(gpa);
    var ca_priv_buf: sys.PathBuf = undefined;
    const ca_priv_path = try sys.pathZ(&ca_priv_buf, "{s}/{s}", .{ dir, ssh.cert.ca_private_name });
    const ca_priv_before = try sys.readFileAlloc(gpa, ca_priv_path, 4096);
    defer gpa.free(ca_priv_before);
    var client = try ssh.keygen.generateFromSeed(gpa, @splat(9), 1, "laptop");
    defer client.deinit(gpa);
    var client_buf: [ssh.clients.line_len]u8 = undefined;
    const client_line = ssh.clients.lineOf(&client_buf, client.public_line).?;

    var fake: FakePrepHelper = .{ .gpa = gpa, .keep_seed = true };
    defer if (fake.seed) |seed| gpa.free(seed);
    const cfg: Config = .{
        .base_disk_path = disk_path,
        .helper_bin = "/fake/ravine-helper",
        .kernel_path = "/fake/Image",
        .spec = .{
            .primary_url = url,
            .mirror_url = null,
            .sha256_hex = &qcow_hex,
            .expected_bytes = qcow2_bytes.len,
            .prepared_disk_bytes = ext4_bytes.len,
            .allow_http_loopback = true,
        },
        .read_env_overrides = false,
        .prep_timeout_ms = 10_000,
        .shutdown_timeout_ms = 5_000,
        .poll_ms = 2,
        .prep_runner = fake.runner(),
    };

    // A list of keys that does not read lets no one in by guesswork: no image is prepared.
    var list_buf: sys.PathBuf = undefined;
    const list_path = try sys.pathZ(&list_buf, "{s}/{s}", .{ dir, ssh.clients.authorized_name });
    {
        const lfd = try sys.open(list_path, .write_create);
        defer sys.close(lfd);
        try sys.writeAll(lfd, "ssh-rsa AAAA laptop\n");
    }
    try sys.chmod(list_path, 0o600);
    try testing.expectError(error.PrepFailed, ensureReady(gpa, cfg));
    try testing.expect(!nonEmptyRegularFile(disk_path));
    try testing.expectEqual(@as(u32, 0), fake.spawns.load(.acquire));
    try sys.unlink(list_path);

    try testing.expectEqual(ssh.clients.Authorized.added, try ssh.clients.authorize(gpa, dir, client.public_line));
    try ensureReady(gpa, cfg);
    try testing.expect(nonEmptyRegularFile(disk_path));

    // The image's setup signs in both keys, embeds TrustedUserCAKeys with the existing CA, and
    // leaves both existing private keys untouched.
    var want_buf: [512]u8 = undefined;
    const want = try std.fmt.bufPrint(&want_buf, "ssh_authorized_keys: [\"{s} ravine-base\", \"{s}\"]\n", .{ own, client_line });
    try testing.expect(std.mem.indexOf(u8, fake.seed.?, want) != null);
    try testing.expect(std.mem.indexOf(u8, fake.seed.?, "/etc/ssh/ravine_user_ca.pub") != null);
    try testing.expect(std.mem.indexOf(u8, fake.seed.?, "TrustedUserCAKeys /etc/ssh/ravine_user_ca.pub") != null);
    try testing.expect(std.mem.indexOf(u8, fake.seed.?, std.mem.trimEnd(u8, existing_ca.public_line, "\n")) != null);
    const private_after = try sys.readFileAlloc(gpa, private_path, 4096);
    defer gpa.free(private_after);
    try testing.expectEqualStrings(private_before, private_after);
    const ca_priv_after = try sys.readFileAlloc(gpa, ca_priv_path, 4096);
    defer gpa.free(ca_priv_after);
    try testing.expectEqualStrings(ca_priv_before, ca_priv_after);
    var after_buf: [ssh.clients.line_len]u8 = undefined;
    try testing.expectEqualStrings(own, try ssh.clients.ensureIdentity(gpa, dir, &after_buf));
}

test "a machine whose image is still being fetched has the key another machine lets in, and the one that signs" {
    const gpa = testing.allocator;
    const Asks = struct {
        var data: [:0]const u8 = "";
        var line: [ssh.clients.line_len]u8 = undefined;
        var identity: ssh.clients.IdentityError!void = error.WriteFailed;
        var signing: ssh.cert.CaError!void = error.WriteFailed;

        /// What a server added meanwhile, and a machine that asks this one to sign its key, ask for.
        fn ask() void {
            var base_buf: sys.PathBuf = undefined;
            const base = sys.pathZ(&base_buf, "{s}/base", .{data}) catch return;
            identity = if (ssh.clients.ensureIdentity(testing.allocator, base, &line)) |_| {} else |err| err;
            signing = if (ssh.cert.ensureCa(testing.allocator, data)) |ca| signs: {
                var held = ca;
                held.deinit(testing.allocator);
                break :signs {};
            } else |err| err;
        }
    };
    const body = "no image";
    const srv = try LocalHttpFixture.start(body);
    defer srv.deinit();
    srv.asked = Asks.ask;
    var url_buf: [64]u8 = undefined;
    var rnd: [8]u8 = undefined;
    try sys.randomBytes(&rnd);
    var data_buf: sys.PathBuf = undefined;
    const data = try sys.pathZ(&data_buf, "/tmp/ravine-bi-key-{x}", .{std.mem.readInt(u64, &rnd, .little)});
    try sys.mkdirExclusive(data);
    defer sys.removeTreeQuiet(gpa, data, 5);
    Asks.data = data;
    var disk_buf: sys.PathBuf = undefined;
    const hex = sha256Hex(body);
    const cfg: Config = .{
        .base_disk_path = try sys.pathZ(&disk_buf, "{s}/base/disk.raw", .{data}),
        .helper_bin = "/fake/ravine-helper",
        .kernel_path = "/fake/Image",
        .spec = .{
            .primary_url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/ubuntu.img", .{srv.port}),
            .mirror_url = null,
            .sha256_hex = &hex,
            .expected_bytes = body.len,
            .allow_http_loopback = true,
        },
        .read_env_overrides = false,
    };
    try testing.expectError(error.ImageRefused, ensureReady(gpa, cfg));
    try testing.expect(srv.hits.load(.acquire) > 0);
    try Asks.identity;
    try Asks.signing;
    // The next preparation keeps the pair it was given.
    const first = Asks.line;
    try testing.expectError(error.ImageRefused, ensureReady(gpa, cfg));
    try Asks.identity;
    try testing.expectEqualStrings(&first, &Asks.line);
}

test "offline failure reports image name and size in status.json and never publishes disk.raw" {
    const gpa = testing.allocator;
    var rnd: [8]u8 = undefined;
    try sys.randomBytes(&rnd);
    var dir_buf: sys.PathBuf = undefined;
    const dir = try sys.pathZ(&dir_buf, "/tmp/ravine-bi-off-{x}", .{std.mem.readInt(u64, &rnd, .little)});
    try sys.mkdirExclusive(dir);
    defer sys.removeTreeQuiet(gpa, dir, 5);

    var disk_buf: sys.PathBuf = undefined;
    const disk_path = try sys.pathZ(&disk_buf, "{s}/disk.raw", .{dir});

    try testing.expectError(error.Offline, ensureReady(gpa, .{
        .base_disk_path = disk_path,
        .helper_bin = "/fake/ravine-helper",
        .kernel_path = "/fake/Image",
        .spec = .{
            .primary_url = "http://127.0.0.1:1/ubuntu.img",
            .mirror_url = null,
            .expected_bytes = 943_232_000,
            .allow_http_loopback = true,
        },
        .read_env_overrides = false,
    }));
    try testing.expect(!nonEmptyRegularFile(disk_path));

    var st_buf: sys.PathBuf = undefined;
    const st_path = try sys.pathZ(&st_buf, "{s}/status.json", .{dir});
    const st = try sys.readFileAlloc(gpa, st_path, 4096);
    defer gpa.free(st);
    try testing.expect(std.mem.indexOf(u8, st, "\"state\":\"offline\"") != null);
    try testing.expect(std.mem.indexOf(u8, st, "943 MB") != null);
    try testing.expect(std.mem.indexOf(u8, st, host_image.display_name) != null);
}

test "the pinned image is the host architecture's: amd64 on x86_64, arm64 on aarch64" {
    const amd64 = pinnedImage(.x86_64);
    try testing.expectEqualStrings("amd64", amd64.arch);
    try testing.expectEqualStrings("https://cloud-images.ubuntu.com/releases/resolute/release-20261129/ubuntu-26.04-server-cloudimg-amd64.img", amd64.primary_url);
    try testing.expectEqualStrings("28e6cfe70a195c262710462f8047639f7948b48adcb4a3f1417fe1a53850ab6d", amd64.sha256_hex);
    try testing.expectEqual(845_607_424, amd64.expected_bytes);
    try testing.expect(std.mem.endsWith(u8, amd64.mirror_url, "/ubuntu-26.04-server-cloudimg-amd64.img"));

    const arm64 = pinnedImage(.aarch64);
    try testing.expectEqualStrings("arm64", arm64.arch);
    try testing.expectEqualStrings("https://cloud-images.ubuntu.com/releases/resolute/release-20261129/ubuntu-26.04-server-cloudimg-arm64.img", arm64.primary_url);
    try testing.expectEqualStrings("acb311a9343b123eab094ffd2bc21ba29dea96a39d40f24f0aff3feef1492a89", arm64.sha256_hex);
    try testing.expectEqual(928_380_928, arm64.expected_bytes);

    for ([_]PinnedImage{ amd64, arm64 }) |image| {
        try testing.expectEqual(download.sha256_hex_len, image.sha256_hex.len);
        try testing.expect(std.mem.indexOf(u8, image.display_name, image.arch) != null);
    }

    // The defaults of a configuration are the host's image, whichever way they are asked for.
    const host = pinnedImage(builtin.cpu.arch);
    const config: Config = .{ .base_disk_path = "/d/disk.raw", .helper_bin = "", .kernel_path = "" };
    for ([_]ImageSpec{ defaultImageSpec(), .{}, config.spec }) |spec| {
        try testing.expectEqualStrings(host.display_name, spec.display_name);
        try testing.expectEqualStrings(host.primary_url, spec.primary_url);
        try testing.expectEqualStrings(host.mirror_url, spec.mirror_url.?);
        try testing.expectEqualStrings(host.sha256_hex, spec.sha256_hex);
        try testing.expectEqual(host.expected_bytes, spec.expected_bytes);
    }
}

/// A base folder whose image is downloaded and converted already: only its preparation is left.
const Converted = struct {
    dir_buf: sys.PathBuf = undefined,
    dir_len: usize = 0,
    disk_buf: sys.PathBuf = undefined,
    disk_len: usize = 0,

    fn make(self: *Converted, rootfs: []const u8) !void {
        return self.makeNamed(rootfs, "");
    }

    /// As `make`, in a folder whose name ends with `tail`.
    fn makeNamed(self: *Converted, rootfs: []const u8, tail: []const u8) !void {
        var rnd: [8]u8 = undefined;
        try sys.randomBytes(&rnd);
        const made = try sys.pathZ(&self.dir_buf, "/tmp/ravine-bi-conv-{x}{s}", .{ std.mem.readInt(u64, &rnd, .little), tail });
        self.dir_len = made.len;
        try sys.mkdirExclusive(made);
        self.disk_len = (try sys.pathZ(&self.disk_buf, "{s}/disk.raw", .{made})).len;
        try sys.writeFileAtomic(made, &convertedName(&download.parseHexSha256(host_image.sha256_hex).?), rootfs);
        writeStatus(made, .converting, 1, 2, "an image", converting_message);
    }

    fn dir(self: *const Converted) [:0]const u8 {
        return self.dir_buf[0..self.dir_len :0];
    }

    fn config(self: *const Converted, runner: ?PrepRunner) Config {
        return .{
            .base_disk_path = self.disk_buf[0..self.disk_len],
            .helper_bin = "/fake/ravine-helper",
            .kernel_path = "/fake/Image",
            .spec = .{ .prepared_disk_bytes = 0 },
            .read_env_overrides = false,
            .prep_timeout_ms = 5_000,
            .shutdown_timeout_ms = 2_000,
            .poll_ms = 2,
            .prep_runner = runner,
        };
    }

    fn remove(self: *const Converted) void {
        sys.removeTreeQuiet(testing.allocator, self.dir(), 5);
    }
};

test "a preparation that fails says so, whatever it failed at, and is not shown under way" {
    const gpa = testing.allocator;
    const NoStart = struct {
        fn spawn(_: *anyopaque, _: PrepLaunch) Error!PrepChild {
            return error.PrepFailed;
        }
    };
    // The image as it is, with no mark of a setup that reached its end.
    const plain = try gpa.alloc(u8, 48 * ext4_image.block_size);
    defer gpa.free(plain);
    try ext4_image.format(plain, true);
    var fake: FakePrepHelper = .{ .gpa = gpa };
    var unused: u8 = 0;
    const Case = struct { err: Error, runner: ?PrepRunner, kernel: []const u8 };
    for ([_]Case{
        .{ .err = error.RuntimeMissing, .runner = null, .kernel = "" },
        .{ .err = error.PrepFailed, .runner = .{ .ctx = &unused, .spawn_fn = NoStart.spawn }, .kernel = "/fake/Image" },
        .{ .err = error.ImageRefused, .runner = fake.runner(), .kernel = "/fake/Image" },
    }) |case| {
        var base: Converted = .{};
        try base.make(plain);
        defer base.remove();
        var cfg = base.config(case.runner);
        cfg.kernel_path = case.kernel;
        try testing.expectError(case.err, ensureReady(gpa, cfg));
        var buf: sys.PathBuf = undefined;
        const st = try sys.readFileAlloc(gpa, try pathIn(&buf, base.dir(), "status.json"), 4096);
        defer gpa.free(st);
        errdefer std.debug.print("detail: {s}\n", .{st});
        try testing.expect(std.mem.indexOf(u8, st, "\"state\":\"failed\"") != null);
        try testing.expect(std.mem.indexOf(u8, st, "\"message\":\"\"") == null);
    }
}

test "the computer of a preparation whose engine was killed is ended by the next one" {
    const gpa = testing.allocator;
    const ext4_bytes = try makeSyntheticExt4(gpa);
    defer gpa.free(ext4_bytes);
    // The sockets fit in the base's own folder, or do not.
    for ([_][]const u8{ "", "-" ++ @as([60]u8, @splat('x')) }) |tail| {
        var base: Converted = .{};
        try base.makeNamed(ext4_bytes, tail);
        defer base.remove();

        // The engine is killed once its helper listens: nothing it would do after is done. What
        // the folder held then is put back.
        const Killed = struct {
            pid: proc.Pid = -1,
            dir: [:0]const u8,
            socks_buf: sys.PathBuf = undefined,
            socks: []const u8 = "",
            noted: ?[]u8 = null,

            fn spawn(ctx: *anyopaque, launch: PrepLaunch) Error!PrepChild {
                const self: *@This() = @ptrCast(@alignCast(ctx));
                const script = "import socket, sys, time\ns = socket.socket(socket.AF_UNIX)\ns.bind(sys.argv[1])\ns.listen(8)\ntime.sleep(60)\n";
                const argv = [_:null]?[*:0]const u8{ "python3", "-I", "-c", script, launch.ctl_sock.ptr };
                self.pid = proc.spawn(.{ .path = "/usr/bin/python3", .argv = &argv, .env = &proc.clean_env, .stdin = .dev_null, .stdout = .dev_null, .stderr = .dev_null }) catch return error.PrepFailed;
                for (0..10_000) |_| {
                    if (socket.connect(launch.ctl_sock)) |fd| {
                        sys.close(fd);
                        break;
                    } else |_| sys.sleepMs(1);
                }
                const socks = std.fs.path.dirname(launch.ctl_sock).?;
                self.socks = std.fmt.bufPrint(&self.socks_buf, "{s}", .{socks}) catch return error.PrepFailed;
                var buf: sys.PathBuf = undefined;
                var kept: sys.PathBuf = undefined;
                if (c.link(launch.ctl_sock.ptr, (pathIn(&kept, self.dir, "kept.sock") catch return error.PrepFailed).ptr) != 0) return error.PrepFailed;
                self.noted = sys.readFileAlloc(testing.allocator, pathIn(&buf, self.dir, "prep.tmp/sockets") catch return error.PrepFailed, 4096) catch null;
                return .{ .ctx = self, .poll_fn = gone, .kill_and_wait_fn = nothing };
            }
            fn gone(_: *anyopaque) ChildStatus {
                return .exited_failed;
            }
            fn nothing(_: *anyopaque) void {}
        };
        var killed: Killed = .{ .dir = base.dir() };
        defer if (killed.noted) |n| gpa.free(n);
        try testing.expectError(error.PrepFailed, ensureReady(gpa, base.config(.{ .ctx = &killed, .spawn_fn = Killed.spawn })));
        var reaped = false;
        defer if (!reaped) {
            _ = c.kill(killed.pid, c.SIG.KILL);
            _ = proc.wait(killed.pid);
        };
        try testing.expect(proc.tryWait(killed.pid) == null);
        // Never where another user could have made it first, on a Mac.
        try testing.expect(tail.len != 0 or std.mem.startsWith(u8, killed.socks, base.dir()));
        if (sys.is_darwin) try testing.expect(!std.mem.startsWith(u8, killed.socks, "/tmp/" ++ sockets_prefix));
        try testing.expectEqual(tail.len != 0, killed.noted != null);
        var buf: sys.PathBuf = undefined;
        const tmp = try pathIn(&buf, base.dir(), "prep.tmp");
        try sys.mkdirPrivate(tmp);
        if (killed.noted) |noted| try sys.writeFileAtomic(tmp, "sockets", noted);
        var socks_buf: sys.PathBuf = undefined;
        const socks = try sys.pathZ(&socks_buf, "{s}", .{killed.socks});
        try sys.mkdirExclusive(socks);
        defer sys.removeTreeQuiet(gpa, socks, 2);
        var kept_buf: sys.PathBuf = undefined;
        var back_buf: sys.PathBuf = undefined;
        try testing.expectEqual(@as(c_int, 0), c.link((try pathIn(&kept_buf, base.dir(), "kept.sock")).ptr, (try pathIn(&back_buf, socks, "ctl.sock")).ptr));

        var fake: FakePrepHelper = .{ .gpa = gpa };
        try ensureReady(gpa, base.config(fake.runner()));
        for (0..5_000) |_| {
            if (proc.tryWait(killed.pid)) |how| {
                reaped = true;
                try testing.expectEqual(proc.Ended.signalled, how);
                break;
            }
            sys.sleepMs(1);
        }
        try testing.expect(reaped);
        try testing.expectError(error.NotFound, sys.stat(socks));
    }
}

test "a preparation's sockets go to a folder of this user's alone before the one all share" {
    var tmp: [32]u8 = undefined;
    var raw: [8]u8 = undefined;
    try sys.randomBytes(&raw);
    const own = try std.fmt.bufPrintSentinel(&tmp, "/tmp/rv-{s}", .{&std.fmt.bytesToHex(raw, .lower)}, 0);
    try sys.mkdirExclusive(own);
    defer sys.removeTreeQuiet(testing.allocator, own, 1);
    const instance: Prep.Instance = @splat('a');
    const Row = struct { tmpdir: ?[]const u8, runtime_dir: ?[]const u8, in: []const u8 };
    const rows = [_]Row{
        .{ .tmpdir = "/tmp", .runtime_dir = own, .in = own },
        .{ .tmpdir = "/tmp/", .runtime_dir = own, .in = own },
        .{ .tmpdir = own, .runtime_dir = "/tmp", .in = own },
        .{ .tmpdir = null, .runtime_dir = own, .in = own },
        .{ .tmpdir = "/tmp", .runtime_dir = null, .in = "/tmp" },
        .{ .tmpdir = null, .runtime_dir = "/nowhere/of/ours", .in = "/tmp" },
    };
    for (rows, 0..) |row, i| {
        errdefer std.debug.print("row {d}\n", .{i});
        var buf: sys.PathBuf = undefined;
        const dir = socketsOutside(&buf, &instance, row.tmpdir, row.runtime_dir) orelse return error.TestUnexpectedResult;
        try testing.expectEqualStrings(row.in, dir[0 .. dir.len - sockets_prefix.len - 1 - instance.len]);
    }
}

test "what stands under a name an earlier preparation noted is left alone unless it is the folder it made" {
    const gpa = testing.allocator;
    const ext4_bytes = try makeSyntheticExt4(gpa);
    defer gpa.free(ext4_bytes);
    // As another user leaves it once the machine restarted: a link to a folder of this user's, a
    // folder others can enter, a link inside one, and names that are not one of these folders'.
    const Case = enum { link, shared, loose_name, other_place, tmp_is_a_link };
    for (std.enums.values(Case)) |case| {
        errdefer std.debug.print("case: {t}\n", .{case});
        var base: Converted = .{};
        try base.make(ext4_bytes);
        defer base.remove();
        var bufs: [5]sys.PathBuf = undefined;
        // What must stay: a file, and a socket nobody may connect to.
        const victim = try pathIn(&bufs[0], base.dir(), "victim");
        try sys.mkdirPrivate(victim);
        try sys.writeFileAtomic(victim, "precious.txt", "precious");
        var raw: [8]u8 = undefined;
        try sys.randomBytes(&raw);
        const hex = std.fmt.bytesToHex(raw, .lower);
        const named = switch (case) {
            .link, .shared => try sys.pathZ(&bufs[1], "/tmp/ravine-prep-{s}", .{&hex}),
            .loose_name => try sys.pathZ(&bufs[1], "/tmp/ravine-prep-{s}", .{hex[0..6]}),
            .other_place => try sys.pathZ(&bufs[1], "{s}/open/ravine-prep-{s}", .{ base.dir(), &hex }),
            .tmp_is_a_link => try sys.pathZ(&bufs[1], "{s}/{s}", .{ victim, &hex }),
        };
        if (case == .other_place) {
            const open = try pathIn(&bufs[2], base.dir(), "open");
            try sys.mkdirPrivate(open);
            try sys.chmod(open, 0o777);
        }
        const kept = if (case == .link) victim else named;
        if (case == .link) {
            try testing.expectEqual(@as(c_int, 0), c.symlink(victim.ptr, named.ptr));
        } else {
            try sys.mkdirExclusive(named);
            try sys.writeFileAtomic(named, "precious.txt", "precious");
            if (case == .shared) try sys.chmod(named, 0o755);
        }
        defer if (case == .link) unlinkQuiet(named) else sys.removeTreeQuiet(gpa, named, 2);
        const listener = try socket.listen(try pathIn(&bufs[3], kept, "ctl.sock"));
        defer sys.close(listener);
        try sys.setNonBlocking(listener);

        const tmp = try pathIn(&bufs[4], base.dir(), "prep.tmp");
        if (case == .tmp_is_a_link) {
            try testing.expectEqual(@as(c_int, 0), c.symlink(victim.ptr, tmp.ptr));
        } else {
            try sys.mkdirPrivate(tmp);
            try sys.writeFileAtomic(tmp, "sockets", named);
        }

        var fake: FakePrepHelper = .{ .gpa = gpa };
        try ensureReady(gpa, base.config(fake.runner()));
        var buf: sys.PathBuf = undefined;
        try testing.expect(nonEmptyRegularFile(try pathIn(&buf, victim, "precious.txt")));
        try testing.expect(nonEmptyRegularFile(try pathIn(&buf, kept, "precious.txt")));
        try testing.expect(c.accept(listener, null, null) < 0);
    }
}

test "an image given in place of the pinned one is not held to the pinned one's size" {
    const own = overridden(.{}, .{ .url = "https://example.com/mine.img", .sha256 = &@as([64]u8, @splat('a')) });
    try testing.expectEqualStrings("https://example.com/mine.img", own.primary_url);
    try testing.expectEqual(@as(u64, 0), own.expected_bytes);
    // Its mirror holds the pinned image.
    try testing.expectEqual(@as(?[]const u8, null), own.mirror_url);
    // A size given is its size, and the pinned image from another address keeps its own.
    try testing.expectEqual(@as(u64, 5), overridden(.{}, .{ .url = "https://example.com/mine.img", .sha256 = &@as([64]u8, @splat('a')), .size = "5" }).expected_bytes);
    const elsewhere = overridden(.{}, .{ .url = "https://example.com/ubuntu.img" });
    try testing.expectEqual(host_image.expected_bytes, elsewhere.expected_bytes);
    try testing.expectEqualStrings(host_image.mirror_url, elsewhere.mirror_url.?);
    var buf: [320]u8 = undefined;
    try testing.expect(std.mem.indexOf(u8, formatOfflineMessage(&buf, own), "MB") == null);
}

test "an image left converted is not prepared for another checksum" {
    const gpa = testing.allocator;
    const ext4_bytes = try makeSyntheticExt4(gpa);
    defer gpa.free(ext4_bytes);
    const qcow2_bytes = try wrapInGptQcow2(gpa, ext4_bytes);
    defer gpa.free(qcow2_bytes);
    const own_hex = sha256Hex(qcow2_bytes);
    const srv = try LocalHttpFixture.start(qcow2_bytes);
    defer srv.deinit();
    var url_buf: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/ubuntu.img", .{srv.port});
    var rnd: [8]u8 = undefined;
    try sys.randomBytes(&rnd);
    var dir_buf: sys.PathBuf = undefined;
    const dir = try sys.pathZ(&dir_buf, "/tmp/ravine-bi-other-{x}", .{std.mem.readInt(u64, &rnd, .little)});
    try sys.mkdirExclusive(dir);
    defer sys.removeTreeQuiet(gpa, dir, 5);
    var disk_buf: sys.PathBuf = undefined;
    const disk_path = try sys.pathZ(&disk_buf, "{s}/disk.raw", .{dir});

    // An image of the person's own, whose preparation does not end well.
    var crashing: FakePrepHelper = .{ .gpa = gpa, .crash_early = true };
    var cfg: Config = .{
        .base_disk_path = disk_path,
        .helper_bin = "/fake/ravine-helper",
        .kernel_path = "/fake/Image",
        .spec = .{
            .primary_url = url,
            .mirror_url = null,
            .sha256_hex = &own_hex,
            .expected_bytes = qcow2_bytes.len,
            .prepared_disk_bytes = ext4_bytes.len,
            .allow_http_loopback = true,
        },
        .read_env_overrides = false,
        .prep_timeout_ms = 5_000,
        .shutdown_timeout_ms = 2_000,
        .poll_ms = 2,
        .prep_runner = crashing.runner(),
    };
    try testing.expectError(error.PrepFailed, ensureReady(gpa, cfg));

    // The pinned image is asked for again: nothing here has its checksum.
    var healthy: FakePrepHelper = .{ .gpa = gpa };
    cfg.prep_runner = healthy.runner();
    cfg.spec.sha256_hex = pinnedImage(.aarch64).sha256_hex;
    try testing.expectError(error.ChecksumMismatch, ensureReady(gpa, cfg));
    try testing.expect(!nonEmptyRegularFile(disk_path));
}
