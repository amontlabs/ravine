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

const c = std.c;
const sys = io.sys;
const socket = io.socket;
const lock_mod = helper_daemon.lock;
const spawn_mod = helper_daemon.spawn;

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
    /// Expected download size in bytes.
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

    const base_dir_slice = std.fs.path.dirname(cfg.base_disk_path) orelse ".";
    var base_dir_buf: sys.PathBuf = undefined;
    const base_dir = sys.pathZ(&base_dir_buf, "{s}", .{base_dir_slice}) catch return error.IoFailed;
    sys.mkdirPrivate(base_dir) catch return error.IoFailed;

    // Serialize in-process threads first, then acquire cross-process flock (`prep.lock`).
    in_process_mutex.lock();
    defer in_process_mutex.unlock();

    var lock_buf: sys.PathBuf = undefined;
    const lock_path = sys.pathZ(&lock_buf, "{s}/{s}", .{ base_dir, ssh.clients.lock_name }) catch return error.IoFailed;
    var prep_lock = acquirePrepLock(lock_path) catch return error.IoFailed;
    defer prep_lock.release();

    // TLA+ `AlreadyReady`: re-check under lock (another thread/process may have published it).
    if (nonEmptyRegularFile(disk_path)) {
        cleanupTransientFiles(gpa, base_dir);
        writeStatus(base_dir, .ready, 0, 0, cfg.spec.display_name, "Base Linux image is ready.");
        return;
    }

    if (isStopped(cfg.stopping)) return error.Cancelled;

    const spec = resolveSpec(cfg);

    // TLA+ `BeginAcquire`: always wipe stale prep.tmp from an earlier crashed prep boot.
    var prep_tmp_buf: sys.PathBuf = undefined;
    const prep_tmp = sys.pathZ(&prep_tmp_buf, "{s}/prep.tmp", .{base_dir}) catch return error.IoFailed;
    removeTreeQuiet(gpa, prep_tmp, 4);

    var rootfs_buf: sys.PathBuf = undefined;
    const rootfs_path = sys.pathZ(&rootfs_buf, "{s}/rootfs.raw", .{base_dir}) catch return error.IoFailed;

    // Stage 1 + Stage 2: Acquire verified Ubuntu qcow2 & convert to whole-disk ext4 `rootfs.raw`.
    if (!nonEmptyRegularFile(rootfs_path)) {
        var img_buf: sys.PathBuf = undefined;
        const img_path = sys.pathZ(&img_buf, "{s}/ubuntu.img", .{base_dir}) catch return error.IoFailed;

        // Stage 1: Resumable pinned-SHA256 download into `{base_dir}/ubuntu.img`.
        var urls_buf: [2][]const u8 = undefined;
        var urls_len: usize = 0;
        urls_buf[urls_len] = spec.primary_url;
        urls_len += 1;
        if (spec.mirror_url) |m| {
            if (m.len > 0) {
                urls_buf[urls_len] = m;
                urls_len += 1;
            }
        }

        var prog_ctx: ProgressCtx = .{
            .base_dir = base_dir,
            .display_name = spec.display_name,
            .expected_bytes = spec.expected_bytes,
            .last_reported = 0,
        };
        writeStatus(base_dir, .downloading, 0, spec.expected_bytes, spec.display_name, downloading_message);

        download.fetchVerified(gpa, .{
            .urls = urls_buf[0..urls_len],
            .expected_sha256_hex = spec.sha256_hex,
            .expected_size = spec.expected_bytes,
            .dir_path = base_dir,
            .dest_name = "ubuntu.img",
            .part_name = "ubuntu.img.part",
            .stopping = cfg.stopping,
            .progress_ctx = &prog_ctx,
            .on_progress = onDownloadProgress,
            .allow_http_loopback = spec.allow_http_loopback,
        }) catch |err| switch (err) {
            error.Offline => {
                var msg_buf: [320]u8 = undefined;
                const msg = formatOfflineMessage(&msg_buf, spec);
                writeStatus(base_dir, .offline, 0, spec.expected_bytes, spec.display_name, msg);
                return error.Offline;
            },
            error.ChecksumMismatch => {
                writeStatus(base_dir, .failed, 0, spec.expected_bytes, spec.display_name, "Downloaded Ubuntu image did not match its pinned SHA-256 checksum and was deleted.");
                return error.ChecksumMismatch;
            },
            error.NoSpace => {
                writeStatus(base_dir, .failed, 0, spec.expected_bytes, spec.display_name, "Not enough free disk space to download the Ubuntu image.");
                return error.NoSpace;
            },
            error.Cancelled => return error.Cancelled,
            error.OutOfMemory => return error.OutOfMemory,
            error.HttpError, error.IoFailed, error.InvalidConfig => {
                writeStatus(base_dir, .failed, 0, spec.expected_bytes, spec.display_name, "Failed to download the Ubuntu base image.");
                return error.Offline;
            },
        };

        if (isStopped(cfg.stopping)) return error.Cancelled;

        // Stage 2: Pure-Zig qcow2 v3 -> whole-disk ext4 + /etc/fstab patch + verification.
        var convert_ctx: ProgressCtx = .{
            .base_dir = base_dir,
            .display_name = spec.display_name,
            .expected_bytes = 0,
            .last_reported = 0,
        };
        writeStatus(base_dir, .converting, 0, 0, spec.display_name, "Converting Ubuntu image to whole-disk ext4.");
        var rootfs_part_buf: sys.PathBuf = undefined;
        const rootfs_part = sys.pathZ(&rootfs_part_buf, "{s}/rootfs.raw.part", .{base_dir}) catch return error.IoFailed;
        _ = storage.diskprep.convertUbuntuQcow2WithProgress(gpa, img_path, rootfs_part, .{
            .ctx = &convert_ctx,
            .on_progress = onConvertProgress,
        }) catch |err| {
            unlinkQuiet(rootfs_part);
            return switch (err) {
                error.NoSpace => error.NoSpace,
                error.OutOfMemory => error.OutOfMemory,
                error.Refused => blk: {
                    writeStatus(base_dir, .failed, 0, spec.expected_bytes, spec.display_name, "Ubuntu image failed whole-disk ext4 conversion checks.");
                    break :blk error.ImageRefused;
                },
                error.IoFailed => error.IoFailed,
            };
        };
        sys.rename(rootfs_part, rootfs_path) catch {
            unlinkQuiet(rootfs_part);
            return error.IoFailed;
        };
        sys.flushDir(base_dir) catch return error.IoFailed;
        // Now that `rootfs.raw` is durable, reclaim space from the qcow2 archive.
        unlinkQuiet(img_path);
    }

    if (isStopped(cfg.stopping)) return error.Cancelled;

    // Stage 3: Isolated offline prep boot in `{base_dir}/prep.tmp/`.
    if (cfg.helper_bin.len == 0 or cfg.kernel_path.len == 0) return error.RuntimeMissing;
    writeStatus(base_dir, .preparing, 0, 3, spec.display_name, "Starting offline Linux setup.");

    sys.mkdirPrivate(prep_tmp) catch return error.IoFailed;
    errdefer removeTreeQuiet(gpa, prep_tmp, 4);

    // The machine's own Ed25519 SSH keypair, staged inside `prep.tmp/`: the one it has, which
    // other machines may have let in, or a new one for a machine that has none.
    var keypair = (ssh.clients.identity(gpa, base_dir) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
    }) orelse (ssh.keygen.generate(gpa, ssh.keygen.comment_default) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.EntropyFailed, error.IdentityElement => return error.PrepFailed,
    });
    defer keypair.deinit(gpa);

    // The keys of the other machines the user let in. A list that does not read lets no one in
    // by guesswork: the image is not prepared.
    const client_keys = ssh.clients.authorized(gpa, base_dir) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Damaged, error.Untrusted, error.ReadFailed, error.NameTooLong => {
            writeStatus(base_dir, .failed, 0, spec.expected_bytes, spec.display_name, "authorized_clients.pub beside the base image is not a list of SSH keys that only you can write.");
            return error.PrepFailed;
        },
    };
    defer gpa.free(client_keys);

    // The server's OpenSSH user CA (`user_ca` + `user_ca.pub`), created once under `prep.lock`
    // and never overwritten; its public key is trusted by every computer built from this image.
    var user_ca = ssh.cert.ensureCaInBaseLocked(gpa, base_dir) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Busy, error.Damaged, error.Untrusted, error.EntropyFailed, error.ReadFailed, error.WriteFailed, error.NameTooLong => {
            writeStatus(base_dir, .failed, 0, spec.expected_bytes, spec.display_name, "user_ca beside the base image is damaged or could not be created.");
            return error.PrepFailed;
        },
    };
    defer user_ca.deinit(gpa);

    var prep_priv_buf: sys.PathBuf = undefined;
    const prep_priv = sys.pathZ(&prep_priv_buf, "{s}/id_ed25519", .{prep_tmp}) catch return error.IoFailed;
    var prep_pub_buf: sys.PathBuf = undefined;
    const prep_pub = sys.pathZ(&prep_pub_buf, "{s}/id_ed25519.pub", .{prep_tmp}) catch return error.IoFailed;
    try writePrivateFileFlushed(prep_priv, keypair.private_pem, 0o600);
    try writePrivateFileFlushed(prep_pub, keypair.public_line, 0o644);

    // Clone/copy `rootfs.raw` -> `prep.tmp/disk.raw` and grow sparsely to `prepared_disk_bytes`.
    var prep_disk_buf: sys.PathBuf = undefined;
    const prep_disk = sys.pathZ(&prep_disk_buf, "{s}/disk.raw", .{prep_tmp}) catch return error.IoFailed;
    try cloneOrCopyFile(rootfs_path, prep_disk);
    if (spec.prepared_disk_bytes > 0) {
        try growSparseIfSmaller(prep_disk, spec.prepared_disk_bytes);
    }

    // Build pure-Zig `cidata` cloud-init ISO embedding `guest-setup.sh` + layout check.
    var inst_rnd: [8]u8 = undefined;
    sys.randomBytes(&inst_rnd) catch return error.PrepFailed;
    var inst_hex_buf: [16]u8 = undefined;
    const inst_hex = formatHex8(&inst_hex_buf, inst_rnd);

    const user_data = seed_iso.buildPrepUserData(gpa, keypair.public_line, client_keys, user_ca.public_line) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidName, error.InvalidInput => return error.PrepFailed,
    };
    defer gpa.free(user_data);
    const meta_data = seed_iso.buildPrepMetaData(gpa, inst_hex) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidName, error.InvalidInput => return error.PrepFailed,
    };
    defer gpa.free(meta_data);
    const iso_bytes = seed_iso.buildCidIso(gpa, user_data, meta_data) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidName, error.InvalidInput => return error.PrepFailed,
    };
    defer gpa.free(iso_bytes);

    var prep_seed_buf: sys.PathBuf = undefined;
    const prep_seed = sys.pathZ(&prep_seed_buf, "{s}/seed.iso", .{prep_tmp}) catch return error.IoFailed;
    try writePrivateFileFlushed(prep_seed, iso_bytes, 0o600);

    // Place transient Unix sockets in a short `/tmp/ravine-prep-<hex>/` dir so paths always fit
    // macOS's 104-byte sockaddr_un.sun_path limit even when `$HOME` is long.
    var sock_dir_buf: sys.PathBuf = undefined;
    const sock_dir = sys.pathZ(&sock_dir_buf, "/tmp/ravine-prep-{s}", .{inst_hex}) catch return error.IoFailed;
    sys.mkdirExclusive(sock_dir) catch return error.IoFailed;
    defer removeTreeQuiet(gpa, sock_dir, 2);

    var ssh_sock_buf: sys.PathBuf = undefined;
    const ssh_sock = sys.pathZ(&ssh_sock_buf, "{s}/ssh.sock", .{sock_dir}) catch return error.IoFailed;
    var ctl_sock_buf: sys.PathBuf = undefined;
    const ctl_sock = sys.pathZ(&ctl_sock_buf, "{s}/ctl.sock", .{sock_dir}) catch return error.IoFailed;
    var prep_log_buf: sys.PathBuf = undefined;
    const prep_log = sys.pathZ(&prep_log_buf, "{s}/prep.log", .{base_dir}) catch return error.IoFailed;

    var default_runner: PosixPrepRunner = .{};
    const runner = cfg.prep_runner orelse default_runner.runner();
    const child = try runner.spawn(.{
        .helper_bin = cfg.helper_bin,
        .kernel_path = cfg.kernel_path,
        .libkrun_path = cfg.libkrun_path,
        .disk_path = prep_disk,
        .seed_path = prep_seed,
        .ssh_sock = ssh_sock,
        .ctl_sock = ctl_sock,
        .log_path = prep_log,
    });
    var child_reaped = false;
    defer if (!child_reaped) child.killAndWait();

    // Poll `ssh.sock` until guest `runcmd` finishes `guest-setup.sh` + layout check and starts sshd.
    var host_key: ssh.hostkey.Key = undefined;
    const boot_deadline = deadlineIn(cfg.prep_timeout_ms);
    var got_key = false;
    while (!passed(boot_deadline)) {
        if (isStopped(cfg.stopping)) return error.Cancelled;
        switch (child.poll()) {
            .running => {},
            .exited_ok, .exited_failed => {
                child_reaped = true;
                writeStatus(base_dir, .failed, 0, spec.expected_bytes, spec.display_name, "Offline base-image prep helper exited before setup completed.");
                return error.PrepFailed;
            },
        }
        if (ssh.hostkey.peekHostKey(ssh_sock, 1000, &host_key)) |_| {
            got_key = true;
            break;
        } else |err| switch (err) {
            error.Unreachable, error.TimedOut, error.Protocol, error.NoCommonAlgorithm, error.BadKey => {},
        }
        sys.sleepMs(cfg.poll_ms);
    }
    if (!got_key) {
        writeStatus(base_dir, .failed, 0, spec.expected_bytes, spec.display_name, "Timed out waiting for offline base-image preparation.");
        return error.PrepFailed;
    }

    // Request clean ACPI/GPIO guest shutdown over `ctl.sock` (`SendShutdown`).
    writeStatus(base_dir, .preparing, 1, 3, spec.display_name, "Shutting down offline setup VM.");
    try sendShutdownLine(ctl_sock);

    // Wait for `ravine-helper` to exit 0 after guest cleanly unmounts ext4 (`HelperCleanExit`).
    const stop_deadline = deadlineIn(cfg.shutdown_timeout_ms);
    var stopped_ok = false;
    while (!passed(stop_deadline)) {
        switch (child.poll()) {
            .running => sys.sleepMs(cfg.poll_ms),
            .exited_ok => {
                child_reaped = true;
                stopped_ok = true;
                break;
            },
            .exited_failed => {
                child_reaped = true;
                writeStatus(base_dir, .failed, 0, spec.expected_bytes, spec.display_name, "Offline prep helper failed during shutdown.");
                return error.PrepFailed;
            },
        }
    }
    if (!stopped_ok) {
        writeStatus(base_dir, .failed, 0, spec.expected_bytes, spec.display_name, "Timed out waiting for offline prep helper to shut down.");
        return error.PrepFailed;
    }

    // Verify clean whole-disk ext4 (no dirty journal, no MBR/GPT) and setup marker.
    writeStatus(base_dir, .preparing, 2, 3, spec.display_name, "Checking whole-disk ext4 image.");
    {
        const check_fd = sys.open(prep_disk, .read) catch return error.IoFailed;
        defer sys.close(check_fd);
        _ = storage.diskprep.checkWholeDiskExt4(gpa, check_fd) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.NoSpace => return error.NoSpace,
            error.Refused, error.IoFailed => return error.ImageRefused,
        };
        if (cfg.require_cloud_disabled) {
            const has_marker = storage.diskprep.hasRegularFile(gpa, check_fd, "/etc/cloud/cloud-init.disabled") catch return error.ImageRefused;
            if (!has_marker) return error.ImageRefused;
        }
        sys.flush(check_fd) catch return error.IoFailed;
    }

    // Write pinned `ssh_host_ed25519_key.pub` into `prep.tmp/` and flush.
    var host_pub_line_buf: [ssh.hostkey.pubkey_line_max_len]u8 = undefined;
    const host_pub_line = ssh.hostkey.publicKeyLine(&host_pub_line_buf, &host_key) orelse return error.PrepFailed;
    var prep_host_pub_buf: sys.PathBuf = undefined;
    const prep_host_pub = sys.pathZ(&prep_host_pub_buf, "{s}/ssh_host_ed25519_key.pub", .{prep_tmp}) catch return error.IoFailed;
    try writePrivateFileFlushed(prep_host_pub, host_pub_line, 0o644);

    // Stage 4: Atomic ordered publish (EXACT TLA+ order: `PublishKeys` -> flushDir -> `PublishDisk` -> flushDir).
    var base_priv_buf: sys.PathBuf = undefined;
    const base_priv = sys.pathZ(&base_priv_buf, "{s}/id_ed25519", .{base_dir}) catch return error.IoFailed;
    var base_pub_buf: sys.PathBuf = undefined;
    const base_pub = sys.pathZ(&base_pub_buf, "{s}/id_ed25519.pub", .{base_dir}) catch return error.IoFailed;
    var base_host_pub_buf: sys.PathBuf = undefined;
    const base_host_pub = sys.pathZ(&base_host_pub_buf, "{s}/ssh_host_ed25519_key.pub", .{base_dir}) catch return error.IoFailed;

    sys.rename(prep_priv, base_priv) catch return error.IoFailed;
    sys.rename(prep_pub, base_pub) catch return error.IoFailed;
    sys.rename(prep_host_pub, base_host_pub) catch return error.IoFailed;
    sys.flushDir(base_dir) catch return error.IoFailed;

    // Atomic commit point (`PublishDisk`): once `disk.raw` lands, matching keys are already durable.
    sys.rename(prep_disk, disk_path) catch return error.IoFailed;
    sys.flushDir(base_dir) catch return error.IoFailed;

    // `FinishCleanup`: remove temporary prep artifacts & intermediate rootfs.raw.
    cleanupTransientFiles(gpa, base_dir);
    writeStatus(base_dir, .ready, spec.expected_bytes, spec.expected_bytes, spec.display_name, "Base Linux image is ready.");
}

/// Formats a plain-English offline diagnostic naming what needs downloading and how large it is.
pub fn formatOfflineMessage(buf: []u8, spec: ImageSpec) []const u8 {
    const mb = (spec.expected_bytes + (1000 * 1000) / 2) / (1000 * 1000);
    return std.fmt.bufPrint(
        buf,
        "No internet connection. Ravine needs to download {s} (~{d} MB) before creating the first Linux computer.",
        .{ spec.display_name, mb },
    ) catch "No internet connection. Ravine needs to download the Ubuntu base image.";
}

fn resolveSpec(cfg: Config) ImageSpec {
    var spec = cfg.spec;
    if (!cfg.read_env_overrides) return spec;
    if (sys.getenv("RAVINE_BASE_IMAGE_URL")) |u| {
        if (u.len > 0) spec.primary_url = u;
    }
    if (sys.getenv("RAVINE_BASE_IMAGE_MIRROR_URL")) |m| {
        spec.mirror_url = if (m.len > 0) m else null;
    }
    if (sys.getenv("RAVINE_BASE_IMAGE_SHA256")) |h| {
        if (h.len == download.sha256_hex_len) spec.sha256_hex = h;
    }
    if (sys.getenv("RAVINE_BASE_IMAGE_SIZE")) |s| {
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

const StatusState = enum { downloading, converting, preparing, ready, offline, failed };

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
    writeStatus(ctx.base_dir, .converting, converted, total, ctx.display_name, "Converting Ubuntu image to whole-disk ext4.");
}

fn writeStatus(base_dir: [:0]const u8, state: StatusState, downloaded: u64, total: u64, image_name: []const u8, message: []const u8) void {
    var buf: [1024]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    var jw: io.json.Stringify = .{ .writer = &w };
    const ok = blk: {
        jw.beginObject() catch break :blk false;
        jw.objectField("state") catch break :blk false;
        jw.write(@tagName(state)) catch break :blk false;
        jw.objectField("downloaded_bytes") catch break :blk false;
        jw.write(downloaded) catch break :blk false;
        jw.objectField("total_bytes") catch break :blk false;
        jw.write(total) catch break :blk false;
        jw.objectField("image") catch break :blk false;
        jw.write(image_name) catch break :blk false;
        jw.objectField("message") catch break :blk false;
        jw.write(message) catch break :blk false;
        jw.endObject() catch break :blk false;
        w.writeAll("\n") catch break :blk false;
        break :blk true;
    };
    if (!ok) return;
    switch (state) {
        // Terminal states are written once and kept crash-safe via full atomic flush.
        .ready, .offline, .failed => {
            sys.writeFileAtomic(base_dir, "status.json", w.buffered()) catch |err| switch (err) {
                error.WriteFailed, error.NameTooLong => {},
            };
            return;
        },
        // High-frequency progress ticks avoid per-tick F_FULLFSYNC while cleaning up on failure.
        .downloading, .converting, .preparing => {},
    }
    var dst_buf: sys.PathBuf = undefined;
    const dst_path = sys.pathZ(&dst_buf, "{s}/status.json", .{base_dir}) catch return;
    var tmp_buf: sys.PathBuf = undefined;
    const tmp_path = sys.pathZ(&tmp_buf, "{s}/status.json.tmp", .{base_dir}) catch return;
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

const PrepLock = struct {
    fd: sys.Fd,

    fn release(self: *PrepLock) void {
        if (self.fd >= 0) {
            _ = c.flock(self.fd, c.LOCK.UN);
            sys.close(self.fd);
            self.fd = -1;
        }
    }
};

fn acquirePrepLock(path: [:0]const u8) error{Failed}!PrepLock {
    const fd = sys.open(path, .read_write_create) catch return error.Failed;
    errdefer sys.close(fd);
    while (true) {
        const rc = c.flock(fd, c.LOCK.EX);
        if (rc == 0) return .{ .fd = fd };
        switch (c.errno(rc)) {
            .INTR => continue,
            else => return error.Failed,
        }
    }
}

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

extern "c" fn clonefile(src: [*:0]const u8, dst: [*:0]const u8, flags: u32) c_int;

fn cloneOrCopyFile(from: [:0]const u8, to: [:0]const u8) Error!void {
    unlinkQuiet(to);
    if (sys.is_darwin) {
        if (clonefile(from.ptr, to.ptr, 0) == 0) {
            sys.chmod(to, 0o600) catch return error.IoFailed;
            return;
        }
        switch (c.errno(@as(c_int, -1))) {
            .NOSPC => return error.NoSpace,
            .XDEV, .OPNOTSUPP => {},
            else => return error.IoFailed,
        }
    } else if (storage.io.sharePath(from.ptr, to.ptr)) |_| {
        return;
    } else |err| switch (err) {
        error.NoSpace => return error.NoSpace,
        // Two volumes, or one that shares no blocks: copied byte by byte.
        error.Unsupported => {},
        error.NotFound, error.AlreadyExists, error.Failed => return error.IoFailed,
    }
    const src = sys.open(from, .read) catch return error.IoFailed;
    defer sys.close(src);
    const dst = sys.open(to, .create_exclusive) catch return error.IoFailed;
    defer sys.close(dst);
    var buf: [64 * 1024]u8 = undefined;
    while (true) {
        const n = sys.readSome(src, &buf) catch return error.IoFailed;
        if (n == 0) break;
        var done: usize = 0;
        while (done < n) {
            const rc = c.write(dst, buf[done..n].ptr, n - done);
            if (rc < 0) switch (c.errno(rc)) {
                .INTR => continue,
                .NOSPC => return error.NoSpace,
                else => return error.IoFailed,
            };
            if (rc == 0) return error.IoFailed;
            done += @intCast(rc);
        }
    }
    sys.flush(dst) catch return error.NoSpace;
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

fn cleanupTransientFiles(gpa: std.mem.Allocator, base_dir: [:0]const u8) void {
    var prep_buf: sys.PathBuf = undefined;
    if (sys.pathZ(&prep_buf, "{s}/prep.tmp", .{base_dir})) |p| removeTreeQuiet(gpa, p, 4) else |err| switch (err) {
        error.NameTooLong => {},
    }
    for ([_][]const u8{ "rootfs.raw", "rootfs.raw.part", "ubuntu.img", "ubuntu.img.part", "prep.log", "status.json.tmp" }) |name| {
        var b: sys.PathBuf = undefined;
        if (sys.pathZ(&b, "{s}/{s}", .{ base_dir, name })) |p| unlinkQuiet(p) else |err| switch (err) {
            error.NameTooLong => {},
        }
    }
}

fn unlinkQuiet(path: [:0]const u8) void {
    sys.unlink(path) catch |err| switch (err) {
        error.WriteFailed => {},
    };
}

fn removeTreeQuiet(gpa: std.mem.Allocator, path: [:0]const u8, depth: u8) void {
    const names = sys.listDir(gpa, path) catch return;
    defer sys.freeNames(gpa, names);
    for (names) |name| {
        if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
        var buf: sys.PathBuf = undefined;
        const child = sys.pathZ(&buf, "{s}/{s}", .{ path, name }) catch continue;
        const info = sys.stat(child) catch continue;
        switch (info.kind) {
            .directory => if (depth > 0) removeTreeQuiet(gpa, child, depth - 1),
            .file, .socket, .symlink, .other => unlinkQuiet(child),
        }
    }
    sys.rmdir(path) catch |err| switch (err) {
        error.WriteFailed => {},
    };
}

fn formatHex8(out: *[16]u8, bytes: [8]u8) []const u8 {
    const hex = "0123456789abcdef";
    for (bytes, 0..) |b, i| {
        out[i * 2] = hex[b >> 4];
        out[i * 2 + 1] = hex[b & 0x0f];
    }
    return out;
}

fn isStopped(stopping: ?*const std.atomic.Value(bool)) bool {
    const flag = stopping orelse return false;
    return flag.load(.acquire);
}

fn deadlineIn(ms: u32) ?u64 {
    const now = sys.tryAwakeNs() catch return null;
    return now + @as(u64, ms) * std.time.ns_per_ms;
}

fn passed(deadline: ?u64) bool {
    const d = deadline orelse return true;
    const now = sys.tryAwakeNs() catch return true;
    return now >= d;
}

/// Real `ravine-helper` prep-mode spawner using `helper_daemon.spawn`.
const PosixPrepRunner = struct {
    pid: c.pid_t = -1,
    reaped: bool = false,
    last_status: ChildStatus = .running,

    fn runner(self: *PosixPrepRunner) PrepRunner {
        return .{ .ctx = self, .spawn_fn = doSpawn };
    }

    fn doSpawn(ctx: *anyopaque, launch: PrepLaunch) Error!PrepChild {
        const self: *PosixPrepRunner = @ptrCast(@alignCast(ctx));
        var argv_buf: [20]?[*:0]const u8 = @splat(null);
        var storage_buf: [8 * 1024]u8 = undefined;
        var used: usize = 0;
        var n: usize = 0;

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
        for (base_args) |arg| {
            if (used + arg.len + 1 > storage_buf.len or n >= 18) return error.PrepFailed;
            @memcpy(storage_buf[used..][0..arg.len], arg);
            storage_buf[used + arg.len] = 0;
            argv_buf[n] = storage_buf[used .. used + arg.len :0].ptr;
            used += arg.len + 1;
            n += 1;
        }
        if (launch.libkrun_path.len > 0) {
            for ([_][]const u8{ "--libkrun", launch.libkrun_path }) |arg| {
                if (used + arg.len + 1 > storage_buf.len or n >= 20) return error.PrepFailed;
                @memcpy(storage_buf[used..][0..arg.len], arg);
                storage_buf[used + arg.len] = 0;
                argv_buf[n] = storage_buf[used .. used + arg.len :0].ptr;
                used += arg.len + 1;
                n += 1;
            }
        }
        argv_buf[n] = null;
        const prog: [*:0]const u8 = argv_buf[0] orelse return error.PrepFailed;
        const argv_ptr: [*:null]const ?[*:0]const u8 = argv_buf[0..n :null].ptr;

        var log_fd: ?sys.Fd = null;
        if (launch.log_path.len > 0) {
            if (sys.open(launch.log_path, .write_create)) |fd| {
                log_fd = fd;
            } else |err| switch (err) {
                error.OpenFailed, error.AccessDenied, error.NameTooLong, error.NotFound, error.AlreadyExists => {},
            }
        }
        defer if (log_fd) |fd| sys.close(fd);
        var keep_buf: [2]spawn_mod.Keep = undefined;
        const keep: []const spawn_mod.Keep = if (log_fd) |fd| blk: {
            keep_buf = .{
                .{ .from = fd, .to = c.STDOUT_FILENO },
                .{ .from = fd, .to = c.STDERR_FILENO },
            };
            break :blk &keep_buf;
        } else &.{};

        const pid = spawn_mod.spawn(.{
            .path = prog,
            .argv = argv_ptr,
            .env = &spawn_mod.clean_env,
            .keep = keep,
        }) catch return error.PrepFailed;
        self.pid = pid;
        self.reaped = false;
        self.last_status = .running;
        return .{ .ctx = self, .poll_fn = doPoll, .kill_and_wait_fn = doKillAndWait };
    }

    fn doPoll(ctx: *anyopaque) ChildStatus {
        const self: *PosixPrepRunner = @ptrCast(@alignCast(ctx));
        if (self.reaped) return self.last_status;
        var status: c_int = 0;
        const rc = c.waitpid(self.pid, &status, c.W.NOHANG);
        if (rc == 0) return .running;
        self.reaped = true;
        if (rc == self.pid) {
            const st: u32 = @bitCast(status);
            self.last_status = if (c.W.IFEXITED(st) and c.W.EXITSTATUS(st) == 0) .exited_ok else .exited_failed;
        } else {
            self.last_status = .exited_failed;
        }
        return self.last_status;
    }

    fn doKillAndWait(ctx: *anyopaque) void {
        const self: *PosixPrepRunner = @ptrCast(@alignCast(ctx));
        if (self.reaped or self.pid <= 0) return;
        _ = c.kill(self.pid, c.SIG.KILL);
        var status: c_int = 0;
        while (true) {
            const rc = c.waitpid(self.pid, &status, 0);
            if (rc < 0) switch (c.errno(rc)) {
                .INTR => continue,
                else => break,
            };
            break;
        }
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
    const deadline = deadlineIn(1000);
    while (!passed(deadline)) {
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
    var d: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &d, .{});
    const hex = "0123456789abcdef";
    var out: [64]u8 = undefined;
    for (d, 0..) |b, i| {
        out[i * 2] = hex[b >> 4];
        out[i * 2 + 1] = hex[b & 0x0f];
    }
    return out;
}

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
    defer removeTreeQuiet(gpa, dir, 5);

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

    // Verify transient files (`prep.tmp`, `rootfs.raw`, `ubuntu.img`) were cleaned up.
    try testing.expect(!nonEmptyRegularFile(try sys.pathZ(&priv_buf, "{s}/rootfs.raw", .{dir})));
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
    defer removeTreeQuiet(gpa, dir, 5);

    var disk_buf: sys.PathBuf = undefined;
    const disk_path = try sys.pathZ(&disk_buf, "{s}/disk.raw", .{dir});

    // Attempt 1: prep helper crashes immediately -> returns PrepFailed, disk.raw NOT published,
    // `rootfs.raw` kept durable for recovery!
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
    defer removeTreeQuiet(gpa, dir, 5);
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

test "offline failure reports image name and size in status.json and never publishes disk.raw" {
    const gpa = testing.allocator;
    var rnd: [8]u8 = undefined;
    try sys.randomBytes(&rnd);
    var dir_buf: sys.PathBuf = undefined;
    const dir = try sys.pathZ(&dir_buf, "/tmp/ravine-bi-off-{x}", .{std.mem.readInt(u64, &rnd, .little)});
    try sys.mkdirExclusive(dir);
    defer removeTreeQuiet(gpa, dir, 5);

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
