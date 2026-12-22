//! Remote Linux server onboarding, verified push install/in-place update, and one-click non-root
//! uninstall (`server-set-up-from-add-server`, `server-updated-and-uninstalled`).
//!
//! Every remote operation runs a compile-time constant POSIX `sh -s` script passed on stdin over
//! `remote.spawn` with validated arguments (`hosts.validSshTarget`, `hosts.validRemoteData`,
//! `validVersion`). No user input is ever interpolated into shell code, no command runs as root or
//! invokes `sudo`, and the server downloads nothing from the network.
//!
//! On install or in-place update, the Mac hashes all six bundled payload files locally with
//! SHA-256, streams them as a private (`0600`) POSIX ustar archive into a `0700` staging directory,
//! and verifies every file's SHA-256 on the server before any `chmod +x` or swap into the three
//! fixed user-owned install paths:
//!
//! - `~/.local/lib/ravine/<version>/`
//! - `~/.local/bin/ravine`
//! - `~/.config/systemd/user/ravine-engine.service`

const std = @import("std");
const builtin = @import("builtin");
const sys = @import("sys.zig");
const hosts = @import("hosts.zig");
const remote = @import("remote.zig");
const proc = @import("proc.zig");
const socket = @import("socket.zig");
const tar = @import("tar.zig");

const c = std.c;
const Sha256 = std.crypto.hash.sha2.Sha256;

/// Maximum length of a Ravine version string.
pub const version_max = 64;
/// Maximum stdout bytes captured from check or uninstall sessions.
const output_max = 64 * 1024;
/// Maximum bytes allowed for a single bundled payload file (512 MiB, well under ustar's 8 GiB limit).
const payload_file_max: u64 = 512 * 1024 * 1024;

/// Whether `v` is a valid Ravine version word: 1 to 64 bytes of `[0-9A-Za-z._-]`, no `..`, no `/`,
/// and not starting with `-` or `.` so no remote tool reads it as a flag or hidden path.
pub fn validVersion(v: []const u8) bool {
    if (v.len == 0 or v.len > version_max) return false;
    if (v[0] == '-' or v[0] == '.') return false;
    if (std.mem.indexOf(u8, v, "..") != null) return false;
    for (v) |ch| {
        if (!(std.ascii.isAlphanumeric(ch) or ch == '.' or ch == '_' or ch == '-')) return false;
    }
    return true;
}

/// Parsed semantic version (`major.minor.patch`, optional `-prerelease`).
pub const Semver = struct {
    major: u32,
    minor: u32,
    patch: u32,
    pre: []const u8 = "",
};

/// Parses `major.minor.patch[-prerelease][+build]` strictly; returns null on any malformed input.
pub fn parseSemver(text: []const u8) ?Semver {
    if (text.len == 0) return null;
    // Drop optional +build metadata.
    const no_build = if (std.mem.indexOfScalar(u8, text, '+')) |plus| text[0..plus] else text;
    if (no_build.len == 0) return null;

    var core = no_build;
    var pre: []const u8 = "";
    if (std.mem.indexOfScalar(u8, no_build, '-')) |dash| {
        core = no_build[0..dash];
        pre = no_build[dash + 1 ..];
        if (pre.len == 0) return null;
    }

    var parts = std.mem.splitScalar(u8, core, '.');
    const maj_s = parts.next() orelse return null;
    const min_s = parts.next() orelse return null;
    const pat_s = parts.next() orelse return null;
    if (parts.next() != null) return null;

    const major = parseUnsignedDecimal(maj_s) orelse return null;
    const minor = parseUnsignedDecimal(min_s) orelse return null;
    const patch = parseUnsignedDecimal(pat_s) orelse return null;
    return .{ .major = major, .minor = minor, .patch = patch, .pre = pre };
}

fn parseUnsignedDecimal(s: []const u8) ?u32 {
    if (s.len == 0) return null;
    for (s) |ch| {
        if (!std.ascii.isDigit(ch)) return null;
    }
    return std.fmt.parseInt(u32, s, 10) catch null;
}

/// Compares two semantic version strings numerically. Returns null if either is not valid semver.
pub fn compareSemver(a_text: []const u8, b_text: []const u8) ?std.math.Order {
    const a = parseSemver(a_text) orelse return null;
    const b = parseSemver(b_text) orelse return null;
    if (a.major != b.major) return std.math.order(a.major, b.major);
    if (a.minor != b.minor) return std.math.order(a.minor, b.minor);
    if (a.patch != b.patch) return std.math.order(a.patch, b.patch);
    // SemVer 2.0.0: a release without pre-release has higher precedence than a pre-release.
    if (a.pre.len == 0 and b.pre.len == 0) return .eq;
    if (a.pre.len == 0) return .gt;
    if (b.pre.len == 0) return .lt;
    var ai = std.mem.splitScalar(u8, a.pre, '.');
    var bi = std.mem.splitScalar(u8, b.pre, '.');
    while (true) {
        const ap = ai.next();
        const bp = bi.next();
        if (ap == null and bp == null) return .eq;
        if (ap == null) return .lt;
        if (bp == null) return .gt;
        const an = parseUnsignedDecimal(ap.?);
        const bn = parseUnsignedDecimal(bp.?);
        if (an != null and bn != null) {
            const ord = std.math.order(an.?, bn.?);
            if (ord != .eq) return ord;
        } else if (an != null and bn == null) {
            return .lt;
        } else if (an == null and bn != null) {
            return .gt;
        } else {
            const ord = std.mem.order(u8, ap.?, bp.?);
            if (ord != .eq) return ord;
        }
    }
}

/// Version and optional wire protocol extracted from `ravine --version` output.
pub const ParsedVersion = struct {
    version: []const u8,
    protocol: ?u16,
};

/// Parses a `ravine --version` output line such as `ravine 0.2.0, protocol 9` or `0.2.0`.
pub fn parseVersionLine(raw: []const u8) ?ParsedVersion {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) return null;

    var rest = trimmed;
    const had_prefix = std.mem.startsWith(u8, rest, "ravine ");
    if (had_prefix) {
        rest = std.mem.trimStart(u8, rest["ravine ".len..], " \t");
    }

    var ver_part = rest;
    var proto: ?u16 = null;
    if (std.mem.indexOfScalar(u8, rest, ',')) |comma| {
        ver_part = std.mem.trim(u8, rest[0..comma], " \t");
        const tail = std.mem.trim(u8, rest[comma + 1 ..], " \t");
        if (std.mem.startsWith(u8, tail, "protocol ")) {
            const p_str = std.mem.trim(u8, tail["protocol ".len..], " \t");
            const p_tok = if (std.mem.indexOfAny(u8, p_str, " \t,")) |sp| p_str[0..sp] else p_str;
            if (parseUnsignedDecimal(p_tok)) |n| proto = std.math.cast(u16, n);
        }
    } else if (std.mem.indexOfAny(u8, rest, " \t")) |sp| {
        ver_part = rest[0..sp];
    }

    if (!validVersion(ver_part)) return null;
    if (!had_prefix and parseSemver(ver_part) == null) return null;
    return .{ .version = ver_part, .protocol = proto };
}

// ---------------------------------------------------------------------------------------------
// Public types: Check, Install, Uninstall
// ---------------------------------------------------------------------------------------------

pub const Platform = enum {
    linux,
    mac,
    other,
};

pub const Outcome = enum {
    unreachable_host,
    root_needed,
    ready,
    installed,
    older_installed,
    newer_installed,
    unsupported_platform,
};

/// The three fixed user-owned install paths on a Linux server.
pub const InstallPaths = struct {
    /// `~/.local/lib/ravine/<version>/`
    lib_dir: []u8,
    /// `~/.local/bin/ravine`
    bin_link: []u8,
    /// `~/.config/systemd/user/ravine-engine.service`
    service_unit: []u8,

    pub fn deinit(self: *InstallPaths, gpa: std.mem.Allocator) void {
        gpa.free(self.lib_dir);
        gpa.free(self.bin_link);
        gpa.free(self.service_unit);
    }
};

/// Builds the three fixed user-owned install display paths for `version`.
pub fn formatInstallPaths(gpa: std.mem.Allocator, version: []const u8) error{OutOfMemory}!InstallPaths {
    const lib_dir = try std.fmt.allocPrint(gpa, "~/.local/lib/ravine/{s}/", .{version});
    errdefer gpa.free(lib_dir);
    const bin_link = try gpa.dupe(u8, "~/.local/bin/ravine");
    errdefer gpa.free(bin_link);
    const service_unit = try gpa.dupe(u8, "~/.config/systemd/user/ravine-engine.service");
    return .{
        .lib_dir = lib_dir,
        .bin_link = bin_link,
        .service_unit = service_unit,
    };
}

pub const CheckOptions = struct {
    ssh_target: []const u8,
    remote_data_dir: ?[]const u8 = null,
    local_version: []const u8,
    local_protocol: u16,
    min_protocol: u16 = 8,
    ssh_path: []const u8 = remote.ssh_default,
    connect_timeout_s: u16 = 10,
};

pub const CheckError = error{
    InvalidTarget,
    InvalidDataDir,
    InvalidVersion,
    NameTooLong,
    OutOfMemory,
};

/// What a check found. A server that was not reached has its outcome and `install_paths` alone.
pub const CheckResult = struct {
    outcome: Outcome = .unreachable_host,
    platform: Platform = .other,
    os_name: []u8 = &.{},
    arch: []u8 = &.{},
    distro: []u8 = &.{},
    home_dir: []u8 = &.{},
    data_dir: []u8 = &.{},
    kvm_ok: bool = false,
    kvm_detail: []u8 = &.{},
    cow_ok: bool = false,
    cow_detail: []u8 = &.{},
    linger_ok: bool = false,
    linger_detail: []u8 = &.{},
    installed_version: ?[]u8 = null,
    installed_protocol: ?u16 = null,
    installed_ravine_path: ?[]u8 = null,
    service_active: bool = false,
    lib_dir_exists: bool = false,
    root_command: ?[]u8 = null,
    install_paths: InstallPaths,

    pub fn deinit(self: *CheckResult, gpa: std.mem.Allocator) void {
        gpa.free(self.os_name);
        gpa.free(self.arch);
        gpa.free(self.distro);
        gpa.free(self.home_dir);
        gpa.free(self.data_dir);
        gpa.free(self.kvm_detail);
        gpa.free(self.cow_detail);
        gpa.free(self.linger_detail);
        if (self.installed_version) |s| gpa.free(s);
        if (self.installed_ravine_path) |s| gpa.free(s);
        if (self.root_command) |s| gpa.free(s);
        self.install_paths.deinit(gpa);
    }
};

pub const InstallPhase = enum {
    programs,
    runtime,
    service,
};

pub const ProgressFn = *const fn (ctx: ?*anyopaque, phase: InstallPhase, bytes_sent: u64, bytes_total: u64) void;

pub const PayloadFile = struct {
    name: []const u8,
    phase: InstallPhase,
    executable: bool,
};

/// The six bundled files pushed to `~/.local/lib/ravine/<version>/`.
pub const payload_files = [_]PayloadFile{
    .{ .name = "ravine", .phase = .programs, .executable = true },
    .{ .name = "ravine-engine", .phase = .programs, .executable = true },
    .{ .name = "ravine-helper", .phase = .programs, .executable = true },
    .{ .name = "libkrun.so", .phase = .runtime, .executable = false },
    .{ .name = "gvproxy", .phase = .runtime, .executable = true },
    .{ .name = "vmlinux", .phase = .runtime, .executable = false },
};

pub const InstallOptions = struct {
    ssh_target: []const u8,
    remote_data_dir: ?[]const u8 = null,
    version: []const u8,
    bundle_dir: []const u8,
    ssh_path: []const u8 = remote.ssh_default,
    connect_timeout_s: u16 = 10,
    progress_fn: ?ProgressFn = null,
    progress_ctx: ?*anyopaque = null,
};

pub const InstallOutcome = enum {
    ok,
    hash_mismatch,
    service_start_failed,
    unreachable_host,
    failed,
};

pub const InstallError = error{
    InvalidTarget,
    InvalidDataDir,
    InvalidVersion,
    InvalidBundle,
    MissingBundleFile,
    BundleReadFailed,
    NameTooLong,
    OutOfMemory,
};

pub const InstallResult = struct {
    outcome: InstallOutcome,
    remote_ravine_path: ?[]u8 = null,
    remote_data_dir: ?[]u8 = null,
    failed_file: ?[]u8 = null,
    journal_command: ?[]u8 = null,
    detail: ?[]u8 = null,

    pub fn deinit(self: *InstallResult, gpa: std.mem.Allocator) void {
        if (self.remote_ravine_path) |s| gpa.free(s);
        if (self.remote_data_dir) |s| gpa.free(s);
        if (self.failed_file) |s| gpa.free(s);
        if (self.journal_command) |s| gpa.free(s);
        if (self.detail) |s| gpa.free(s);
    }
};

pub const UninstallOptions = struct {
    ssh_target: []const u8,
    remote_data_dir: ?[]const u8 = null,
    ssh_path: []const u8 = remote.ssh_default,
    connect_timeout_s: u16 = 10,
};

pub const UninstallOutcome = enum {
    ok,
    unreachable_host,
    failed,
};

pub const UninstallError = error{
    InvalidTarget,
    InvalidDataDir,
    InvalidHomeDir,
    NameTooLong,
    WriteFailed,
    OutOfMemory,
};

pub const UninstallResult = struct {
    outcome: UninstallOutcome,
    kept_data_dir: ?[]u8 = null,
    removed_service: bool = false,
    removed_bin: bool = false,
    removed_lib: bool = false,

    pub fn deinit(self: *UninstallResult, gpa: std.mem.Allocator) void {
        if (self.kept_data_dir) |s| gpa.free(s);
    }
};

// ---------------------------------------------------------------------------------------------
// Compile-time constant POSIX remote scripts (ZERO interpolated user input, ZERO sudo, ZERO network)
// ---------------------------------------------------------------------------------------------

pub const check_script: []const u8 =
    \\{
    \\  DATA_ARG="${1:-}"
    \\  os=$(uname -s 2>/dev/null || true)
    \\  arch=$(uname -m 2>/dev/null || true)
    \\  distro=""
    \\  if [ -r /etc/os-release ]; then
    \\    while IFS= read -r line; do
    \\      case "$line" in
    \\        PRETTY_NAME=*)
    \\          distro=${line#PRETTY_NAME=}
    \\          distro=${distro#\"}; distro=${distro%\"}
    \\          distro=${distro#\'}; distro=${distro%\'}
    \\          break
    \\          ;;
    \\      esac
    \\    done < /etc/os-release
    \\  elif [ "$os" = "Darwin" ] && command -v sw_vers >/dev/null 2>&1; then
    \\    ver=$(sw_vers -productVersion 2>/dev/null || true)
    \\    if [ -n "$ver" ]; then distro="macOS $ver"; fi
    \\  fi
    \\  if [ -n "$DATA_ARG" ]; then
    \\    data_dir="$DATA_ARG"
    \\  elif [ "$os" = "Darwin" ]; then
    \\    data_dir="$HOME/Library/Application Support/Ravine"
    \\  else
    \\    data_dir="$HOME/.local/share/ravine"
    \\  fi
    \\  kvm_state="na"
    \\  cow_state="na"
    \\  cow_detail=""
    \\  linger_state="na"
    \\  if [ "$os" = "Linux" ]; then
    \\    if [ ! -e /dev/kvm ]; then
    \\      kvm_state="missing"
    \\    elif [ -r /dev/kvm ] && [ -w /dev/kvm ]; then
    \\      kvm_state="ok"
    \\    else
    \\      kvm_state="denied"
    \\    fi
    \\    cow_probe="$data_dir"
    \\    while [ -n "$cow_probe" ] && [ ! -e "$cow_probe" ]; do
    \\      parent=${cow_probe%/*}
    \\      if [ "$parent" = "$cow_probe" ] || [ -z "$parent" ]; then
    \\        cow_probe="/"
    \\        break
    \\      fi
    \\      cow_probe="$parent"
    \\    done
    \\    if [ -z "$cow_probe" ]; then cow_probe="/"; fi
    \\    fstype=$(stat -f -c %T "$cow_probe" 2>/dev/null || true)
    \\    case "$fstype" in
    \\      btrfs)
    \\        cow_state="ok"
    \\        cow_detail="Btrfs"
    \\        ;;
    \\      xfs)
    \\        xfs_bin=""
    \\        if command -v xfs_info >/dev/null 2>&1; then
    \\          xfs_bin=xfs_info
    \\        elif [ -x /usr/sbin/xfs_info ]; then
    \\          xfs_bin=/usr/sbin/xfs_info
    \\        elif [ -x /sbin/xfs_info ]; then
    \\          xfs_bin=/sbin/xfs_info
    \\        fi
    \\        if [ -n "$xfs_bin" ]; then
    \\          xinfo=$("$xfs_bin" "$cow_probe" 2>/dev/null || true)
    \\          case "$xinfo" in
    \\            *reflink=1*)
    \\              cow_state="ok"
    \\              cow_detail="XFS reflink"
    \\              ;;
    \\            *reflink=0*)
    \\              cow_state="no"
    \\              cow_detail="XFS without reflink"
    \\              ;;
    \\            *)
    \\              cow_state="ok"
    \\              cow_detail="XFS"
    \\              ;;
    \\          esac
    \\        else
    \\          cow_state="ok"
    \\          cow_detail="XFS"
    \\        fi
    \\        ;;
    \\      "ext2/ext3"|ext2|ext3|ext4)
    \\        cow_state="no"
    \\        cow_detail="ext4 (no reflink)"
    \\        ;;
    \\      tmpfs)
    \\        cow_state="no"
    \\        cow_detail="tmpfs (no reflink)"
    \\        ;;
    \\      "")
    \\        cow_state="no"
    \\        cow_detail="unknown"
    \\        ;;
    \\      *)
    \\        cow_state="no"
    \\        cow_detail="$fstype (no reflink)"
    \\        ;;
    \\    esac
    \\    user_name="${USER:-}"
    \\    if [ -z "$user_name" ]; then
    \\      user_name=$(id -un 2>/dev/null || true)
    \\    fi
    \\    linger_state="off"
    \\    if [ -n "$user_name" ] && [ -f "/var/lib/systemd/linger/$user_name" ]; then
    \\      linger_state="on"
    \\    elif [ -n "$user_name" ] && command -v loginctl >/dev/null 2>&1; then
    \\      lv=$(loginctl show-user "$user_name" -p Linger --value 2>/dev/null || true)
    \\      if [ "$lv" = "yes" ]; then
    \\        linger_state="on"
    \\      fi
    \\    fi
    \\  fi
    \\  ravine_bin=""
    \\  if [ -f "$HOME/.local/bin/ravine" ] && [ -x "$HOME/.local/bin/ravine" ]; then
    \\    ravine_bin="$HOME/.local/bin/ravine"
    \\  else
    \\    found_bin=$(command -v ravine 2>/dev/null || true)
    \\    if [ -n "$found_bin" ] && [ -f "$found_bin" ] && [ -x "$found_bin" ]; then
    \\      ravine_bin="$found_bin"
    \\    elif [ "$os" = "Darwin" ]; then
    \\      for cand in /opt/homebrew/bin/ravine /usr/local/bin/ravine /Applications/Ravine.app/Contents/Helpers/ravine; do
    \\        if [ -f "$cand" ] && [ -x "$cand" ]; then
    \\          ravine_bin="$cand"
    \\          break
    \\        fi
    \\      done
    \\    fi
    \\  fi
    \\  ravine_ver=""
    \\  if [ -n "$ravine_bin" ]; then
    \\    ravine_ver=$("$ravine_bin" --version 2>/dev/null | head -n 1 || true)
    \\  fi
    \\  service_active="no"
    \\  if command -v systemctl >/dev/null 2>&1; then
    \\    if systemctl --user is-active --quiet ravine-engine.service 2>/dev/null; then
    \\      service_active="yes"
    \\    fi
    \\  fi
    \\  lib_exists="no"
    \\  if [ -d "$HOME/.local/lib/ravine" ]; then
    \\    lib_exists="yes"
    \\  fi
    \\  printf 'RAVINE_CHECK_BEGIN\n'
    \\  printf 'os=%s\n' "$os"
    \\  printf 'arch=%s\n' "$arch"
    \\  printf 'distro=%s\n' "$distro"
    \\  printf 'home=%s\n' "$HOME"
    \\  printf 'data_dir=%s\n' "$data_dir"
    \\  printf 'kvm_state=%s\n' "$kvm_state"
    \\  printf 'cow_state=%s\n' "$cow_state"
    \\  printf 'cow_detail=%s\n' "$cow_detail"
    \\  printf 'linger_state=%s\n' "$linger_state"
    \\  printf 'ravine_path=%s\n' "$ravine_bin"
    \\  printf 'ravine_version=%s\n' "$ravine_ver"
    \\  printf 'service_active=%s\n' "$service_active"
    \\  printf 'lib_exists=%s\n' "$lib_exists"
    \\  printf 'RAVINE_CHECK_END\n'
    \\  exit 0
    \\}
    \\
;

pub const install_script: []const u8 =
    \\{
    \\  umask 077
    \\  VER="$1"
    \\  DATA_ARG="${2:-}"
    \\  if [ -z "$VER" ] || [ -z "$HOME" ]; then
    \\    printf 'RAVINE_ERR missing_args\n'
    \\    exit 1
    \\  fi
    \\  HOME_CLEAN=${HOME%/}
    \\  if [ -z "$HOME_CLEAN" ]; then HOME_CLEAN="$HOME"; fi
    \\  LIB="$HOME_CLEAN/.local/lib/ravine"
    \\  LIB_EXISTED=0
    \\  if [ -d "$LIB" ]; then LIB_EXISTED=1; fi
    \\  mkdir -p "$LIB" || exit 1
    \\  STAGE="$LIB/.staging-$VER-$$"
    \\  rm -rf "$STAGE"
    \\  mkdir -m 0700 "$STAGE" || exit 1
    \\  cleanup_stage() {
    \\    rm -rf "$STAGE"
    \\    if [ "$LIB_EXISTED" -eq 0 ]; then
    \\      rmdir "$LIB" 2>/dev/null || true
    \\    fi
    \\  }
    \\  BIN="$HOME_CLEAN/.local/bin/ravine"
    \\  check_bin_target() {
    \\    if [ -e "$BIN" ] || [ -L "$BIN" ]; then
    \\      BIN_OK=0
    \\      if [ -L "$BIN" ]; then
    \\        BIN_TARGET=$(readlink "$BIN" 2>/dev/null || true)
    \\        case "$BIN_TARGET" in
    \\          ".."|*"/.."|*"/../"*|"../"*) ;;
    \\          "$HOME_CLEAN/.local/lib/ravine/"*) BIN_OK=1 ;;
    \\        esac
    \\      fi
    \\      if [ "$BIN_OK" -ne 1 ]; then
    \\        cleanup_stage
    \\        printf 'RAVINE_ERR file_in_way\n'
    \\        exit 1
    \\      fi
    \\    fi
    \\  }
    \\  check_bin_target
    \\  printf 'RAVINE_READY\n'
    \\  MANIFEST="$STAGE/.manifest"
    \\  : > "$MANIFEST"
    \\  GOT_END=0
    \\  while IFS=' ' read -r fname fhash; do
    \\    if [ "$fname" = "END" ]; then
    \\      GOT_END=1
    \\      break
    \\    fi
    \\    case "$fname" in
    \\      ravine|ravine-engine|ravine-helper|libkrun.so|gvproxy|vmlinux) ;;
    \\      *) cleanup_stage; printf 'RAVINE_ERR bad_manifest\n'; exit 1 ;;
    \\    esac
    \\    if [ -z "$fhash" ]; then
    \\      cleanup_stage; printf 'RAVINE_ERR bad_manifest\n'; exit 1
    \\    fi
    \\    printf '%s %s\n' "$fname" "$fhash" >> "$MANIFEST"
    \\  done
    \\  if [ "$GOT_END" -ne 1 ]; then
    \\    cleanup_stage; printf 'RAVINE_ERR truncated_manifest\n'; exit 1
    \\  fi
    \\  printf 'RAVINE_STREAM\n'
    \\  if ! tar -xf - -C "$STAGE"; then
    \\    cleanup_stage; printf 'RAVINE_ERR tar_failed\n'; exit 1
    \\  fi
    \\  hash_of() {
    \\    if command -v sha256sum >/dev/null 2>&1; then
    \\      sha256sum "$1" | { IFS=' ' read -r h _ && printf '%s\n' "$h"; }
    \\    elif command -v shasum >/dev/null 2>&1; then
    \\      shasum -a 256 "$1" | { IFS=' ' read -r h _ && printf '%s\n' "$h"; }
    \\    else
    \\      return 1
    \\    fi
    \\  }
    \\  while IFS=' ' read -r fname expected; do
    \\    if [ ! -f "$STAGE/$fname" ] || [ -L "$STAGE/$fname" ]; then
    \\      cleanup_stage
    \\      printf 'RAVINE_HASH_MISMATCH %s\n' "$fname"
    \\      exit 1
    \\    fi
    \\    actual=$(cd "$STAGE" && hash_of "$fname" 2>/dev/null || true)
    \\    if [ -z "$actual" ] || [ "$actual" != "$expected" ]; then
    \\      cleanup_stage
    \\      printf 'RAVINE_HASH_MISMATCH %s\n' "$fname"
    \\      exit 1
    \\    fi
    \\  done < "$MANIFEST"
    \\  rm -f "$MANIFEST"
    \\  chmod 0755 "$STAGE/ravine" "$STAGE/ravine-engine" "$STAGE/ravine-helper" "$STAGE/gvproxy" || { cleanup_stage; exit 1; }
    \\  chmod 0644 "$STAGE/libkrun.so" "$STAGE/vmlinux" || { cleanup_stage; exit 1; }
    \\  chmod 0755 "$STAGE" || { cleanup_stage; exit 1; }
    \\  check_bin_target
    \\  DEST="$LIB/$VER"
    \\  OLD=""
    \\  if [ -e "$DEST" ]; then
    \\    OLD="$LIB/.old-$VER-$$"
    \\    rm -rf "$OLD"
    \\    mv "$DEST" "$OLD" || { cleanup_stage; exit 1; }
    \\  fi
    \\  if ! mv "$STAGE" "$DEST"; then
    \\    if [ -n "$OLD" ]; then mv "$OLD" "$DEST" 2>/dev/null || true; fi
    \\    cleanup_stage
    \\    exit 1
    \\  fi
    \\  if [ -n "$OLD" ]; then rm -rf "$OLD"; fi
    \\  mkdir -p "$HOME_CLEAN/.local/bin" || exit 1
    \\  if [ -d "$BIN" ] && [ ! -L "$BIN" ]; then
    \\    printf 'RAVINE_ERR file_in_way\n'
    \\    exit 1
    \\  fi
    \\  ln -sfn "$DEST/ravine" "$HOME_CLEAN/.local/bin/.ravine.tmp.$$" || exit 1
    \\  mv -f "$HOME_CLEAN/.local/bin/.ravine.tmp.$$" "$BIN" || {
    \\    rm -f "$HOME_CLEAN/.local/bin/.ravine.tmp.$$"
    \\    exit 1
    \\  }
    \\  UNIT_DIR="$HOME_CLEAN/.config/systemd/user"
    \\  mkdir -p "$UNIT_DIR" || exit 1
    \\  UNIT_TMP="$UNIT_DIR/.ravine-engine.service.tmp.$$"
    \\  if [ -n "$DATA_ARG" ]; then
    \\    DATA_DIR="$DATA_ARG"
    \\    EXEC_LINE="ExecStart=%h/.local/lib/ravine/$VER/ravine-engine --driver helper --systemd-scope --data $DATA_ARG --helper %h/.local/lib/ravine/$VER/ravine-helper --libkrun %h/.local/lib/ravine/$VER/libkrun.so --gvproxy %h/.local/lib/ravine/$VER/gvproxy --kernel %h/.local/lib/ravine/$VER/vmlinux --base-disk $DATA_ARG/base/disk.raw"
    \\  else
    \\    DATA_DIR="$HOME_CLEAN/.local/share/ravine"
    \\    EXEC_LINE="ExecStart=%h/.local/lib/ravine/$VER/ravine-engine --driver helper --systemd-scope --helper %h/.local/lib/ravine/$VER/ravine-helper --libkrun %h/.local/lib/ravine/$VER/libkrun.so --gvproxy %h/.local/lib/ravine/$VER/gvproxy --kernel %h/.local/lib/ravine/$VER/vmlinux --base-disk %h/.local/share/ravine/base/disk.raw"
    \\  fi
    \\  printf '[Unit]\nDescription=Ravine engine\n\n[Service]\nType=exec\n%s\nKillMode=process\nTimeoutStopSec=90\nRestart=on-failure\nRestartSec=5\nUMask=0077\nLimitCORE=0\nNoNewPrivileges=yes\n\n[Install]\nWantedBy=default.target\n' "$EXEC_LINE" > "$UNIT_TMP" || { rm -f "$UNIT_TMP"; exit 1; }
    \\  chmod 0644 "$UNIT_TMP" || { rm -f "$UNIT_TMP"; exit 1; }
    \\  mv -f "$UNIT_TMP" "$UNIT_DIR/ravine-engine.service" || { rm -f "$UNIT_TMP"; exit 1; }
    \\  printf 'RAVINE_PHASE service\n'
    \\  if ! (systemctl --user daemon-reload >/dev/null && systemctl --user enable ravine-engine.service >/dev/null && systemctl --user restart ravine-engine.service >/dev/null && systemctl --user is-active --quiet ravine-engine.service); then
    \\    printf 'RAVINE_SERVICE_FAILED\nHOME=%s\nDATA=%s\n' "$HOME_CLEAN" "$DATA_DIR"
    \\    exit 1
    \\  fi
    \\  printf 'RAVINE_OK\nHOME=%s\nDATA=%s\n' "$HOME_CLEAN" "$DATA_DIR"
    \\  exit 0
    \\}
    \\
;

pub const uninstall_script: []const u8 =
    \\{
    \\  DATA_ARG="${1:-}"
    \\  if [ -z "$HOME" ]; then
    \\    exit 1
    \\  fi
    \\  HOME_CLEAN=${HOME%/}
    \\  if [ -z "$HOME_CLEAN" ]; then HOME_CLEAN="$HOME"; fi
    \\  if [ -n "$DATA_ARG" ]; then
    \\    DATA_DIR="$DATA_ARG"
    \\  else
    \\    DATA_DIR="$HOME_CLEAN/.local/share/ravine"
    \\  fi
    \\  REMOVED_SERVICE=0
    \\  REMOVED_BIN=0
    \\  REMOVED_LIB=0
    \\  if command -v systemctl >/dev/null 2>&1; then
    \\    systemctl --user disable --now ravine-engine.service >/dev/null 2>&1 || true
    \\  fi
    \\  UNIT="$HOME_CLEAN/.config/systemd/user/ravine-engine.service"
    \\  if [ -e "$UNIT" ] || [ -L "$UNIT" ]; then
    \\    rm -f "$UNIT" || exit 1
    \\    REMOVED_SERVICE=1
    \\  fi
    \\  if command -v systemctl >/dev/null 2>&1; then
    \\    systemctl --user daemon-reload >/dev/null 2>&1 || true
    \\  fi
    \\  BIN="$HOME_CLEAN/.local/bin/ravine"
    \\  if [ -L "$BIN" ]; then
    \\    TARGET=$(readlink "$BIN" 2>/dev/null || true)
    \\    case "$TARGET" in
    \\      *"/.."|*"/../"*|"../"*) ;;
    \\      "$HOME_CLEAN/.local/lib/ravine/"*)
    \\        rm -f "$BIN" || exit 1
    \\        REMOVED_BIN=1
    \\        ;;
    \\    esac
    \\  fi
    \\  LIB="$HOME_CLEAN/.local/lib/ravine"
    \\  if [ -d "$LIB" ] && [ ! -L "$LIB" ]; then
    \\    rm -rf "$LIB" || exit 1
    \\    REMOVED_LIB=1
    \\  fi
    \\  printf 'RAVINE_UNINSTALLED\nDATA=%s\nREMOVED_SERVICE=%s\nREMOVED_BIN=%s\nREMOVED_LIB=%s\n' "$DATA_DIR" "$REMOVED_SERVICE" "$REMOVED_BIN" "$REMOVED_LIB"
    \\  exit 0
    \\}
    \\
;

// ---------------------------------------------------------------------------------------------
// 1. Read-only server check
// ---------------------------------------------------------------------------------------------

/// Runs the compile-time constant read-only POSIX check script over SSH and classifies whether
/// the server is ready, needs root prerequisites, already has Ravine installed (same/older/newer),
/// is an unsupported platform, or is unreachable.
pub fn checkServer(gpa: std.mem.Allocator, opts: CheckOptions) CheckError!CheckResult {
    if (!hosts.validSshTarget(opts.ssh_target)) return error.InvalidTarget;
    if (opts.remote_data_dir) |d| {
        if (!hosts.validRemoteData(d)) return error.InvalidDataDir;
    }
    if (!validVersion(opts.local_version)) return error.InvalidVersion;

    var ssh_buf: sys.PathBuf = undefined;
    const ssh_z = try sys.pathZ(&ssh_buf, "{s}", .{opts.ssh_path});
    var words: [5][]const u8 = undefined;
    const ran = try remote.runBounded(gpa, ssh_z, opts.ssh_target, scriptCommand(&words, null, opts.remote_data_dir), .{
        .connect_timeout_s = opts.connect_timeout_s,
        .input = check_script,
        .stdout_max = output_max,
    });
    defer if (ran) |r| r.deinit(gpa);
    const said: ?CheckSaid = if (ran) |r| switch (r.ended) {
        .exited => |code| if (code == 0) CheckSaid.read(r.stdout) else null,
        .signalled, .gone => null,
    } else null;

    var res: CheckResult = .{ .install_paths = try formatInstallPaths(gpa, opts.local_version) };
    errdefer res.deinit(gpa);
    if (said) |s| try fillCheck(gpa, &res, s, opts);
    return res;
}

/// The command that runs a script given on its standard input with the arguments given.
fn scriptCommand(buf: *[5][]const u8, version: ?[]const u8, data_dir: ?[]const u8) []const []const u8 {
    buf[0..3].* = .{ "sh", "-s", "--" };
    var n: usize = 3;
    for ([_]?[]const u8{ version, data_dir }) |given| {
        buf[n] = given orelse continue;
        n += 1;
    }
    return if (n == 3) buf[0..2] else buf[0..n];
}

/// What `check_script` printed: a line `<name>=<value>` for each field, between its two markers.
const CheckSaid = struct {
    os: []const u8 = "",
    arch: []const u8 = "",
    distro: []const u8 = "",
    home: []const u8 = "",
    data_dir: []const u8 = "",
    kvm_state: []const u8 = "",
    cow_state: []const u8 = "",
    cow_detail: []const u8 = "",
    linger_state: []const u8 = "",
    ravine_path: []const u8 = "",
    ravine_version: []const u8 = "",
    service_active: []const u8 = "",
    lib_exists: []const u8 = "",

    /// Null when the output holds no whole block. What a login shell printed around it is not
    /// read, nor is a line of another name.
    fn read(stdout: []const u8) ?CheckSaid {
        var said: ?CheckSaid = null;
        var lines = std.mem.splitScalar(u8, stdout, '\n');
        while (lines.next()) |raw| {
            const line = std.mem.trimEnd(u8, raw, "\r");
            if (std.mem.eql(u8, line, "RAVINE_CHECK_END")) return said;
            if (std.mem.eql(u8, line, "RAVINE_CHECK_BEGIN") and said == null) said = .{};
            const s = if (said) |*s| s else continue;
            const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
            inline for (@typeInfo(CheckSaid).@"struct".field_names) |name| {
                if (std.mem.eql(u8, line[0..eq], name)) @field(s, name) = line[eq + 1 ..];
            }
        }
        return null;
    }
};

/// Fills `res` from what the server said. What it holds already is `res.deinit`'s to free, also
/// when this fails.
fn fillCheck(gpa: std.mem.Allocator, res: *CheckResult, said: CheckSaid, opts: CheckOptions) error{OutOfMemory}!void {
    const is = std.mem.eql;
    res.platform = if (is(u8, said.os, "Linux")) .linux else if (is(u8, said.os, "Darwin")) .mac else .other;
    res.service_active = is(u8, said.service_active, "yes");
    res.lib_dir_exists = is(u8, said.lib_exists, "yes");
    res.os_name = try gpa.dupe(u8, said.os);
    res.arch = try gpa.dupe(u8, said.arch);
    res.distro = try gpa.dupe(u8, if (said.distro.len > 0) said.distro else said.os);
    res.home_dir = try gpa.dupe(u8, said.home);
    res.data_dir = try gpa.dupe(u8, said.data_dir);
    if (said.ravine_path.len > 0) res.installed_ravine_path = try gpa.dupe(u8, said.ravine_path);
    const installed = parseVersionLine(said.ravine_version);
    if (installed) |v| {
        res.installed_version = try gpa.dupe(u8, v.version);
        res.installed_protocol = v.protocol;
    }

    const kvm, const cow, const linger = switch (res.platform) {
        .linux => linux: {
            res.kvm_ok = is(u8, said.kvm_state, "ok");
            res.cow_ok = is(u8, said.cow_state, "ok");
            res.linger_ok = is(u8, said.linger_state, "on");
            break :linux .{
                if (res.kvm_ok) "kvm group" else if (is(u8, said.kvm_state, "missing")) "/dev/kvm not found" else "/dev/kvm permission denied",
                if (said.cow_detail.len > 0) said.cow_detail else if (res.cow_ok) "CoW supported" else "unsupported filesystem",
                if (res.linger_ok) "on" else "User linger off",
            };
        },
        .mac => mac: {
            res.kvm_ok = true;
            res.cow_ok = true;
            res.linger_ok = true;
            break :mac .{ "Virtualization.framework", "APFS", "launchd" };
        },
        .other => .{ "unsupported", "unsupported", "unsupported" },
    };
    const store_hint = if (res.platform == .linux and !res.cow_ok) "; mount an XFS/Btrfs store or run linux-setup-xfs-store.sh init" else "";
    res.kvm_detail = try gpa.dupe(u8, kvm);
    res.cow_detail = try std.mem.concat(gpa, u8, &.{ cow, store_hint });
    res.linger_detail = try gpa.dupe(u8, linger);

    const relation = classifyInstalledVersion(res.installed_version, res.installed_protocol, opts.local_version, opts.local_protocol, opts.min_protocol);
    res.outcome = checkOutcome(res, relation);
    if (res.outcome == .root_needed) {
        res.root_command = try buildRootCommand(gpa, opts.ssh_target, opts.remote_data_dir, !res.kvm_ok, !res.linger_ok, !res.cow_ok);
    }
}

fn checkOutcome(res: *const CheckResult, relation: ?VersionRelation) Outcome {
    const prepared = res.kvm_ok and res.cow_ok and res.linger_ok;
    switch (res.platform) {
        .linux => {
            if (!std.mem.eql(u8, res.arch, "x86_64") and !std.mem.eql(u8, res.arch, "amd64")) return .unsupported_platform;
            return switch (relation orelse return if (prepared) .ready else .root_needed) {
                .newer => .newer_installed,
                .same => if (prepared or res.service_active) .installed else .root_needed,
                .older => if (prepared) .older_installed else .root_needed,
            };
        },
        .mac => return switch (relation orelse return .unsupported_platform) {
            .same => .installed,
            .older => .older_installed,
            .newer => .newer_installed,
        },
        .other => return .unsupported_platform,
    }
}

const VersionRelation = enum { same, older, newer };

fn classifyInstalledVersion(
    installed_version: ?[]const u8,
    installed_protocol: ?u16,
    local_version: []const u8,
    local_protocol: u16,
    min_protocol: u16,
) ?VersionRelation {
    const remote_ver = installed_version orelse return null;
    if (installed_protocol) |rp| {
        if (rp > local_protocol) return .newer;
        if (rp < min_protocol) return .older;
    }
    if (compareSemver(remote_ver, local_version)) |ord| {
        return switch (ord) {
            .lt => .older,
            .gt => .newer,
            .eq => blk: {
                if (installed_protocol) |rp| {
                    if (rp < local_protocol) break :blk .older;
                }
                break :blk .same;
            },
        };
    }
    if (std.mem.eql(u8, remote_ver, local_version)) return .same;
    if (installed_protocol) |rp| {
        if (rp < local_protocol) return .older;
        if (rp > local_protocol) return .newer;
        return .same;
    }
    return .older;
}

/// Builds the single copy-paste root command when Linux prerequisites are missing.
/// `ssh_target` and optional `remote_data_dir` are already validated by `hosts.validSshTarget`
/// and `hosts.validRemoteData`, so neither can break out of single quotes.
fn buildRootCommand(
    gpa: std.mem.Allocator,
    ssh_target: []const u8,
    remote_data_dir: ?[]const u8,
    need_kvm: bool,
    need_linger: bool,
    need_cow: bool,
) error{OutOfMemory}!?[]u8 {
    if (!need_kvm and !need_linger and !need_cow) return null;
    var inner: std.ArrayList(u8) = .empty;
    defer inner.deinit(gpa);

    if (need_kvm) {
        try inner.appendSlice(gpa, "sudo usermod -aG kvm $USER");
    }
    if (need_linger) {
        if (inner.items.len > 0) try inner.appendSlice(gpa, " && ");
        try inner.appendSlice(gpa, "sudo loginctl enable-linger $USER");
    }
    if (need_cow) {
        if (inner.items.len > 0) try inner.appendSlice(gpa, " && ");
        if (remote_data_dir) |d| {
            try inner.appendSlice(gpa, "sudo linux-setup-xfs-store.sh init ");
            try inner.appendSlice(gpa, d);
            try inner.appendSlice(gpa, " 64G");
        } else {
            try inner.appendSlice(gpa, "sudo linux-setup-xfs-store.sh init \"$HOME/.local/share/ravine\" 64G");
        }
    }
    return try std.fmt.allocPrint(gpa, "ssh -t {s} '{s}'", .{ ssh_target, inner.items });
}

// ---------------------------------------------------------------------------------------------
// 2. Verified push install & in-place update
// ---------------------------------------------------------------------------------------------

/// The six payload files of a bundle, each open and hashed before anything is sent, and read from
/// the same descriptor when it is: what is sent is what was hashed.
const Bundle = struct {
    files: [payload_files.len]File = undefined,
    opened: usize = 0,
    /// The bytes of each phase's files.
    totals: std.EnumArray(InstallPhase, u64) = .initFill(0),

    const File = struct { fd: sys.Fd, size: u64, sha256_hex: [64]u8 };

    /// Fills `self`, which the caller closes, also after a failure.
    fn open(self: *Bundle, dir: []const u8) InstallError!void {
        for (payload_files) |payload| {
            var path_buf: sys.PathBuf = undefined;
            const file = try openAndHashLocalFile(try sys.pathZ(&path_buf, "{s}/{s}", .{ std.mem.trimEnd(u8, dir, "/"), payload.name }));
            self.files[self.opened] = file;
            self.opened += 1;
            self.totals.getPtr(payload.phase).* += file.size;
        }
    }

    fn close(self: *Bundle) void {
        for (self.files[0..self.opened]) |file| sys.close(file.fd);
    }
};

/// Pushes all six bundled payload files from `opts.bundle_dir` over a single SSH invocation,
/// verifies every SHA-256 on the server before any `chmod +x`, atomically installs into the
/// three fixed paths under `~/.local` and `~/.config/systemd/user/`, and starts the user service.
pub fn installServer(gpa: std.mem.Allocator, opts: InstallOptions) InstallError!InstallResult {
    if (!hosts.validSshTarget(opts.ssh_target)) return error.InvalidTarget;
    if (opts.remote_data_dir) |d| {
        if (!hosts.validRemoteData(d)) return error.InvalidDataDir;
    }
    if (!validVersion(opts.version)) return error.InvalidVersion;
    if (opts.bundle_dir.len == 0) return error.InvalidBundle;

    var bundle: Bundle = .{};
    defer bundle.close();
    try bundle.open(opts.bundle_dir);

    var ssh_buf: sys.PathBuf = undefined;
    const ssh_z = try sys.pathZ(&ssh_buf, "{s}", .{opts.ssh_path});
    var words: [5][]const u8 = undefined;
    const session = remote.spawn(ssh_z, opts.ssh_target, scriptCommand(&words, opts.version, opts.remote_data_dir), opts.connect_timeout_s) catch |err| switch (err) {
        error.BadWord => return error.InvalidTarget,
        error.SpawnFailed => return .{ .outcome = .unreachable_host },
    };
    var push: Push = .{ .gpa = gpa, .opts = &opts, .bundle = &bundle, .fd = session.fd };
    defer push.deinit();
    {
        errdefer remote.reap(session.pid);
        defer sys.close(session.fd);
        try push.run();
    }
    return push.result(remote.wait(session.pid));
}

/// An install under way: what `install_script` is sent, and what it said.
const Push = struct {
    gpa: std.mem.Allocator,
    opts: *const InstallOptions,
    bundle: *const Bundle,
    fd: sys.Fd,
    reader: LineReader = .{},
    /// The session took no more: nothing else is sent, and what it says is still read.
    send_failed: bool = false,
    said_ok: bool = false,
    said_service_failed: bool = false,
    mismatch: ?[]u8 = null,
    home: ?[]u8 = null,
    data: ?[]u8 = null,
    detail: ?[]u8 = null,

    fn deinit(self: *Push) void {
        for ([_]?[]u8{ self.mismatch, self.home, self.data, self.detail }) |text| {
            if (text) |s| self.gpa.free(s);
        }
    }

    /// The script, then the hashes once it is ready for them, then the files once it has them all,
    /// then what it says to its end.
    fn run(self: *Push) InstallError!void {
        self.send(install_script);
        if (try self.reaches("RAVINE_READY")) {
            try self.sendManifest();
            if (try self.reaches("RAVINE_STREAM")) try self.sendArchive();
        }
        _ = c.shutdown(self.fd, c.SHUT.WR);
        while (self.reader.nextLine(self.fd)) |line| try self.take(line);
    }

    fn send(self: *Push, bytes: []const u8) void {
        if (self.send_failed) return;
        socket.sendAll(self.fd, bytes) catch |err| switch (err) {
            error.SendFailed => self.send_failed = true,
        };
    }

    fn report(self: *const Push, phase: InstallPhase, sent: u64, total: u64) void {
        if (self.opts.progress_fn) |progress| progress(self.opts.progress_ctx, phase, sent, total);
    }

    /// Reads up to the line `marker`: false when the script says an error, or ends, before it.
    fn reaches(self: *Push, marker: []const u8) InstallError!bool {
        if (self.send_failed) return false;
        while (self.reader.nextLine(self.fd)) |line| {
            if (std.mem.eql(u8, line, marker)) return true;
            if (std.mem.startsWith(u8, line, error_prefix)) {
                try self.take(line);
                return false;
            }
        }
        return false;
    }

    const error_prefix = "RAVINE_ERR ";

    /// Keeps what a line of the script says.
    fn take(self: *Push, line: []const u8) error{OutOfMemory}!void {
        if (std.mem.eql(u8, line, "RAVINE_PHASE service")) return self.report(.service, 0, 1);
        if (std.mem.eql(u8, line, "RAVINE_SERVICE_FAILED")) self.said_service_failed = true;
        if (std.mem.eql(u8, line, "RAVINE_OK")) self.said_ok = true;
        const mismatch_prefix = "RAVINE_HASH_MISMATCH ";
        for ([_]struct { []const u8, *?[]u8 }{
            .{ mismatch_prefix, &self.mismatch },
            .{ "HOME=", &self.home },
            .{ "DATA=", &self.data },
            .{ error_prefix, &self.detail },
        }) |named| {
            const prefix, const slot = named;
            if (!std.mem.startsWith(u8, line, prefix)) continue;
            const text = line[prefix.len..];
            try replaceDupe(self.gpa, slot, if (slot == &self.mismatch) std.mem.trim(u8, text, " \t") else text);
        }
    }

    /// The name and the SHA-256 of each file, one a line, then `END`.
    fn sendManifest(self: *Push) InstallError!void {
        var buf: [1024]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        for (payload_files, self.bundle.files) |payload, file| {
            w.print("{s} {s}\n", .{ payload.name, file.sha256_hex }) catch return error.InvalidBundle;
        }
        w.writeAll("END\n") catch return error.InvalidBundle;
        self.send(w.buffered());
    }

    /// The files as a POSIX ustar archive, each 0600: none can run before the script checked it.
    fn sendArchive(self: *Push) InstallError!void {
        var sent: std.EnumArray(InstallPhase, u64) = .initFill(0);
        var phase: ?InstallPhase = null;
        for (payload_files, self.bundle.files) |payload, file| {
            const total = self.bundle.totals.get(payload.phase);
            if (phase != payload.phase) self.report(payload.phase, 0, total);
            phase = payload.phase;
            self.send(&tar.buildFileHeader(payload.name, 0o600, file.size, 0));
            var buf: [64 * 1024]u8 = undefined;
            var offset: u64 = 0;
            while (offset < file.size) {
                const want: usize = @intCast(@min(file.size - offset, buf.len));
                const n = sys.preadFull(file.fd, buf[0..want], offset) catch return error.BundleReadFailed;
                if (n == 0) return error.BundleReadFailed;
                self.send(buf[0..n]);
                if (self.send_failed) return;
                offset += n;
                sent.getPtr(payload.phase).* += n;
                self.report(payload.phase, sent.get(payload.phase), total);
            }
            self.send(tar.pad_zeros[0..tar.padLen(file.size)]);
        }
        // Two empty blocks end an archive.
        for (0..2) |_| self.send(&tar.pad_zeros);
    }

    /// What the install came to, once the session ended as `ended` says.
    fn result(self: *Push, ended: remote.Ended) error{OutOfMemory}!InstallResult {
        const code: ?u8 = switch (ended) {
            .exited => |code| code,
            .signalled, .gone => null,
        };
        var res: InstallResult = .{ .outcome = if (self.mismatch != null)
            .hash_mismatch
        else if (self.said_service_failed)
            .service_start_failed
        else if (self.said_ok and code == 0 and !self.send_failed)
            .ok
        else if (code == 255)
            .unreachable_host
        else
            .failed };
        errdefer res.deinit(self.gpa);
        switch (res.outcome) {
            .hash_mismatch => {
                res.failed_file = handOver(&self.mismatch);
                return res;
            },
            .service_start_failed => res.journal_command = try std.fmt.allocPrint(self.gpa, "ssh {s} journalctl --user -u ravine-engine -n 40", .{self.opts.ssh_target}),
            .ok => self.report(.service, 1, 1),
            .unreachable_host, .failed => {
                res.detail = handOver(&self.detail);
                return res;
            },
        }
        if (self.home) |home| res.remote_ravine_path = try std.fmt.allocPrint(self.gpa, "{s}/.local/bin/ravine", .{std.mem.trimEnd(u8, home, "/")});
        res.remote_data_dir = handOver(&self.data);
        res.detail = handOver(&self.detail);
        return res;
    }
};

fn handOver(slot: *?[]u8) ?[]u8 {
    defer slot.* = null;
    return slot.*;
}

fn replaceDupe(gpa: std.mem.Allocator, slot: *?[]u8, text: []const u8) error{OutOfMemory}!void {
    const copy = try gpa.dupe(u8, text);
    if (slot.*) |old| gpa.free(old);
    slot.* = copy;
}

fn openAndHashLocalFile(path: [:0]const u8) InstallError!Bundle.File {
    const fd = sys.open(path, .read) catch |err| switch (err) {
        error.NotFound => return error.MissingBundleFile,
        error.NameTooLong => return error.NameTooLong,
        error.AccessDenied, error.OpenFailed, error.AlreadyExists => return error.BundleReadFailed,
    };
    errdefer sys.close(fd);
    const info = sys.fstat(fd) catch |err| switch (err) {
        error.ReadFailed => return error.BundleReadFailed,
    };
    if (info.size > payload_file_max) return error.BundleReadFailed;

    var hasher = Sha256.init(.{});
    var buf: [64 * 1024]u8 = undefined;
    var total: u64 = 0;
    while (true) {
        const n = sys.readSome(fd, &buf) catch |err| switch (err) {
            error.ReadFailed => return error.BundleReadFailed,
        };
        if (n == 0) break;
        hasher.update(buf[0..n]);
        total += n;
    }
    if (total != info.size) return error.BundleReadFailed;

    var digest: [32]u8 = undefined;
    hasher.final(&digest);
    return .{
        .fd = fd,
        .size = info.size,
        .sha256_hex = std.fmt.bytesToHex(digest, .lower),
    };
}

// ---------------------------------------------------------------------------------------------
// 3. One-click non-root uninstall (remote over SSH and local)
// ---------------------------------------------------------------------------------------------

/// Removes the three fixed user-owned Ravine install paths on a remote Linux server over SSH
/// without sudo, leaving the data directory completely untouched and reporting its path.
pub fn uninstallServer(gpa: std.mem.Allocator, opts: UninstallOptions) UninstallError!UninstallResult {
    if (!hosts.validSshTarget(opts.ssh_target)) return error.InvalidTarget;
    if (opts.remote_data_dir) |d| {
        if (!hosts.validRemoteData(d)) return error.InvalidDataDir;
    }

    var ssh_buf: sys.PathBuf = undefined;
    const ssh_z = try sys.pathZ(&ssh_buf, "{s}", .{opts.ssh_path});

    var words: [5][]const u8 = undefined;
    const ran = (try remote.runBounded(gpa, ssh_z, opts.ssh_target, scriptCommand(&words, null, opts.remote_data_dir), .{
        .connect_timeout_s = opts.connect_timeout_s,
        .input = uninstall_script,
        .stdout_max = output_max,
    })) orelse return .{ .outcome = .unreachable_host };
    defer ran.deinit(gpa);
    switch (ran.ended) {
        .exited => |code| if (code != 0) return .{ .outcome = if (code == 255) .unreachable_host else .failed },
        .signalled, .gone => return .{ .outcome = .failed },
    }

    var res: UninstallResult = .{ .outcome = .failed };
    errdefer res.deinit(gpa);
    var lines = std.mem.splitScalar(u8, ran.stdout, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        if (std.mem.eql(u8, line, "RAVINE_UNINSTALLED")) res.outcome = .ok;
        if (std.mem.startsWith(u8, line, "DATA=")) try replaceDupe(gpa, &res.kept_data_dir, line["DATA=".len..]);
        if (std.mem.eql(u8, line, "REMOVED_SERVICE=1")) res.removed_service = true;
        if (std.mem.eql(u8, line, "REMOVED_BIN=1")) res.removed_bin = true;
        if (std.mem.eql(u8, line, "REMOVED_LIB=1")) res.removed_lib = true;
    }
    if (res.outcome == .ok) return res;
    // An output without the script's own last word is no report of what was removed.
    res.deinit(gpa);
    return .{ .outcome = .failed };
}

/// Removes the three fixed user-owned Ravine install paths locally under `home_dir` without sudo,
/// leaving `remote_data_dir` (or `<home_dir>/.local/share/ravine`) completely untouched.
pub fn uninstallLocal(gpa: std.mem.Allocator, home_dir: []const u8, remote_data_dir: ?[]const u8) UninstallError!UninstallResult {
    if (home_dir.len == 0 or home_dir[0] != '/') return error.InvalidHomeDir;
    if (std.mem.indexOfScalar(u8, home_dir, 0) != null) return error.InvalidHomeDir;
    if (remote_data_dir) |d| {
        if (!hosts.validRemoteData(d)) return error.InvalidDataDir;
    }

    const home_clean = std.mem.trimEnd(u8, home_dir, "/");
    const kept_data = if (remote_data_dir) |d|
        try gpa.dupe(u8, d)
    else
        try std.fmt.allocPrint(gpa, "{s}/.local/share/ravine", .{home_clean});
    errdefer gpa.free(kept_data);

    if (builtin.os.tag == .linux) {
        runUserSystemctlQuiet(&.{ "systemctl", "--user", "disable", "--now", "ravine-engine.service" });
    }

    var res: UninstallResult = .{ .outcome = .ok };
    var unit_buf: sys.PathBuf = undefined;
    const unit_z = try sys.pathZ(&unit_buf, "{s}/.config/systemd/user/ravine-engine.service", .{home_clean});
    if (try kindAt(unit_z) != null) {
        try sys.unlink(unit_z);
        res.removed_service = true;
    }

    if (builtin.os.tag == .linux) {
        runUserSystemctlQuiet(&.{ "systemctl", "--user", "daemon-reload" });
    }

    var lib_buf: sys.PathBuf = undefined;
    const lib_z = try sys.pathZ(&lib_buf, "{s}/.local/lib/ravine", .{home_clean});
    var bin_buf: sys.PathBuf = undefined;
    const bin_z = try sys.pathZ(&bin_buf, "{s}/.local/bin/ravine", .{home_clean});
    if (try kindAt(bin_z) == .symlink) {
        var target_buf: [sys.path_max]u8 = undefined;
        const n = std.math.cast(usize, c.readlink(bin_z.ptr, &target_buf, target_buf.len)) orelse 0;
        if (n < target_buf.len and pointsInto(target_buf[0..n], lib_z)) {
            try sys.unlink(bin_z);
            res.removed_bin = true;
        }
    }
    if (try kindAt(lib_z) == .directory) {
        try sys.removeTree(gpa, lib_z, 32);
        res.removed_lib = true;
    }
    res.kept_data_dir = kept_data;
    return res;
}

/// What is at `path`, a link read as itself; null when nothing is.
fn kindAt(path: [:0]const u8) error{ NameTooLong, WriteFailed }!?sys.Info.Kind {
    const info = sys.stat(path) catch |err| return switch (err) {
        error.NotFound => null,
        error.NameTooLong => error.NameTooLong,
        error.AccessDenied, error.OpenFailed, error.AlreadyExists => error.WriteFailed,
    };
    return info.kind;
}

/// Whether the link target `target` is under the directory `dir`, with no `..` that leaves it.
fn pointsInto(target: []const u8, dir: []const u8) bool {
    if (!std.mem.startsWith(u8, target, dir) or target.len <= dir.len or target[dir.len] != '/') return false;
    var parts = std.mem.splitScalar(u8, target, '/');
    while (parts.next()) |part| {
        if (std.mem.eql(u8, part, "..")) return false;
    }
    return true;
}

// ---------------------------------------------------------------------------------------------
// Internal helpers
// ---------------------------------------------------------------------------------------------

/// Reads a session's lines through one buffer, so that a marker and the lines that came with it are
/// each handed out. A line longer than the buffer is cut to it, and the rest of it is passed over
/// before the next is read: its end is never taken for a line of its own.
const LineReader = struct {
    buf: [4096]u8 = undefined,
    pos: usize = 0,
    len: usize = 0,
    passing_over: bool = false,
    eof: bool = false,

    /// The next line, without its end, until the next call; null at the end of the stream.
    fn nextLine(self: *LineReader, fd: sys.Fd) ?[]const u8 {
        while (true) {
            const held = self.buf[self.pos..self.len];
            const end = std.mem.indexOfScalar(u8, held, '\n');
            const full = end == null and held.len == self.buf.len;
            if (end != null or full or (self.eof and held.len > 0)) {
                const line = held[0 .. end orelse held.len];
                self.pos += line.len + @intFromBool(end != null);
                const rest_of_line = self.passing_over;
                self.passing_over = full;
                if (rest_of_line) continue;
                return std.mem.trimEnd(u8, line, "\r");
            }
            if (self.eof) return null;
            std.mem.copyForwards(u8, &self.buf, held);
            self.len = held.len;
            self.pos = 0;
            const got = sys.readSome(fd, self.buf[self.len..]) catch |err| switch (err) {
                // A stream that cannot be read says no more.
                error.ReadFailed => {
                    self.eof = true;
                    continue;
                },
            };
            self.eof = got == 0;
            self.len += got;
        }
    }
};

fn runUserSystemctlQuiet(args: []const [:0]const u8) void {
    const paths = [_][:0]const u8{ "/usr/bin/systemctl", "/bin/systemctl" };
    const bin = for (paths) |p| {
        if (c.access(p.ptr, c.X_OK) == 0) break p;
    } else return;
    var argv: [8]?[*:0]const u8 = @splat(null);
    if (args.len >= argv.len) return;
    for (args, 0..) |a, i| argv[i] = a.ptr;
    const pid = proc.spawn(.{
        .path = bin,
        .argv = @ptrCast(&argv),
        .stdin = .dev_null,
        .stdout = .dev_null,
        .stderr = .dev_null,
    }) catch return;
    _ = proc.wait(pid);
}

// ---------------------------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------------------------

const testing = std.testing;

fn makeTempDir(buf: *sys.PathBuf, prefix: []const u8) ![:0]const u8 {
    var rnd: [8]u8 = undefined;
    try sys.randomBytes(&rnd);
    const p = try sys.pathZ(buf, "/tmp/{s}-{x}", .{ prefix, std.mem.readInt(u64, &rnd, .little) });
    try sys.mkdirExclusive(p);
    return p;
}

fn cleanupTree(gpa: std.mem.Allocator, dir: [:0]const u8) void {
    sys.removeTreeQuiet(gpa, dir, 32);
}

fn writeExecutable(dir: [:0]const u8, name: []const u8, body: []const u8, buf: *sys.PathBuf) ![:0]const u8 {
    return remote.writeTestExecutable(dir, name, body, 0o755, buf);
}

fn writeFixtureFile(dir: [:0]const u8, name: []const u8, body: []const u8) !void {
    var buf: sys.PathBuf = undefined;
    const path = try sys.pathZ(&buf, "{s}/{s}", .{ dir, name });
    const fd = try sys.open(path, .write_create);
    defer sys.close(fd);
    try sys.writeAll(fd, body);
}

fn makeFakeBundle(root: [:0]const u8, buf: *sys.PathBuf) ![:0]const u8 {
    const bundle = try sys.pathZ(buf, "{s}/bundle", .{root});
    try sys.mkdirPrivate(bundle);
    try writeFixtureFile(bundle, "ravine", "#!/bin/sh\necho 'ravine 0.2.0, protocol 9'\n");
    try writeFixtureFile(bundle, "ravine-engine", "ELF_FAKE_RAVINE_ENGINE_BINARY_PAYLOAD_0123456789");
    try writeFixtureFile(bundle, "ravine-helper", "ELF_FAKE_RAVINE_HELPER_BINARY_PAYLOAD_ABCDEFGHIJ");
    try writeFixtureFile(bundle, "libkrun.so", "ELF_FAKE_LIBKRUN_SHARED_OBJECT_PAYLOAD_KLMNOPQRST");
    try writeFixtureFile(bundle, "gvproxy", "ELF_FAKE_GVPROXY_BINARY_PAYLOAD_UVWXYZ0123456789");
    try writeFixtureFile(bundle, "vmlinux", "ELF_FAKE_VMLINUX_KERNEL_IMAGE_PAYLOAD_9876543210");
    return bundle;
}

fn runCasesParallel(
    comptime count: usize,
    ctx: anytype,
    comptime func: fn (usize, std.mem.Allocator, @TypeOf(ctx)) anyerror!void,
) !void {
    const Worker = struct {
        idx: usize = 0,
        ctx: @TypeOf(ctx) = undefined,
        gpa: std.heap.DebugAllocator(.{}) = .init,
        err: ?anyerror = null,

        fn run(w: *@This()) void {
            func(w.idx, w.gpa.allocator(), w.ctx) catch |err| {
                w.err = err;
            };
        }
    };
    var workers: [count]Worker = @splat(.{});
    var threads: [count]std.Thread = undefined;
    var spawned: usize = 0;
    var deinited = false;
    defer {
        for (0..spawned) |i| threads[i].join();
        if (!deinited) {
            for (0..count) |i| _ = workers[i].gpa.deinit();
        }
    }
    for (0..count) |i| {
        workers[i] = .{ .idx = i, .ctx = ctx };
        threads[i] = try std.Thread.spawn(.{}, Worker.run, .{&workers[i]});
        spawned += 1;
    }
    for (0..spawned) |i| threads[i].join();
    spawned = 0;
    deinited = true;
    var leaked = false;
    for (0..count) |i| {
        switch (workers[i].gpa.deinit()) {
            .leak => leaked = true,
            .ok => {},
        }
    }
    for (workers) |w| {
        if (w.err) |err| return err;
    }
    try testing.expect(!leaked);
}

test "version validation, semver comparison, and version line parsing" {
    for ([_][]const u8{ "0.2.0", "1.0.0-rc.1", "0.10.2_dev", "2026.12" }) |ok| {
        try testing.expect(validVersion(ok));
    }
    for ([_][]const u8{ "", "-0.2.0", ".0.2.0", "0.2..0", "../0.2.0", "0.2/0", "0.2 0", "0.2;id", &@as([version_max + 1]u8, @splat('1')) }) |bad| {
        try testing.expect(!validVersion(bad));
    }

    try testing.expectEqual(@as(?std.math.Order, .eq), compareSemver("0.2.0", "0.2.0"));
    try testing.expectEqual(@as(?std.math.Order, .lt), compareSemver("0.1.4", "0.2.0"));
    try testing.expectEqual(@as(?std.math.Order, .gt), compareSemver("0.10.0", "0.2.0"));
    try testing.expectEqual(@as(?std.math.Order, .lt), compareSemver("0.2.0-rc.1", "0.2.0"));
    try testing.expectEqual(@as(?std.math.Order, .lt), compareSemver("0.2.0-rc.2", "0.2.0-rc.10"));
    try testing.expectEqual(@as(?std.math.Order, null), compareSemver("not-a-ver", "0.2.0"));

    const pv1 = parseVersionLine("ravine 0.2.0, protocol 9\n").?;
    try testing.expectEqualStrings("0.2.0", pv1.version);
    try testing.expectEqual(@as(?u16, 9), pv1.protocol);

    const pv2 = parseVersionLine("0.1.4").?;
    try testing.expectEqualStrings("0.1.4", pv2.version);
    try testing.expectEqual(@as(?u16, null), pv2.protocol);

    try testing.expect(parseVersionLine("usage: some other tool") == null);
    try testing.expect(parseVersionLine("") == null);
}

test "invalid ssh_target, remote_data_dir, or version are rejected before running ssh" {
    const gpa = testing.allocator;
    var root_buf: sys.PathBuf = undefined;
    const root = try makeTempDir(&root_buf, "ravine-setup-val");
    defer cleanupTree(gpa, root);

    var marker_buf: sys.PathBuf = undefined;
    const marker = try sys.pathZ(&marker_buf, "{s}/ran", .{root});
    var body_buf: [512]u8 = undefined;
    const body = try std.fmt.bufPrint(&body_buf, "touch '{s}'\nexit 0", .{marker});
    var ssh_buf: sys.PathBuf = undefined;
    const fake_ssh = try remote.writeFakeSsh(root, "ssh", body, &ssh_buf);

    try testing.expectError(error.InvalidTarget, checkServer(gpa, .{
        .ssh_target = "-oProxyCommand=evil",
        .local_version = "0.2.0",
        .local_protocol = 9,
        .ssh_path = fake_ssh,
    }));
    try testing.expectError(error.InvalidDataDir, checkServer(gpa, .{
        .ssh_target = "me@gpu-box",
        .remote_data_dir = "/srv/ravine;id",
        .local_version = "0.2.0",
        .local_protocol = 9,
        .ssh_path = fake_ssh,
    }));
    try testing.expectError(error.InvalidVersion, checkServer(gpa, .{
        .ssh_target = "me@gpu-box",
        .local_version = "../evil",
        .local_protocol = 9,
        .ssh_path = fake_ssh,
    }));
    try testing.expectError(error.InvalidVersion, installServer(gpa, .{
        .ssh_target = "me@gpu-box",
        .version = "0.2.0;id",
        .bundle_dir = root,
        .ssh_path = fake_ssh,
    }));
    try testing.expectError(error.InvalidTarget, uninstallServer(gpa, .{
        .ssh_target = "me@gpu box",
        .ssh_path = fake_ssh,
    }));
    // Fake ssh was never invoked.
    try testing.expectError(error.NotFound, sys.stat(marker));
}

test "checkServer: fresh Linux server passing all 4 checks is ready with fixed install paths and zero interpolated target" {
    const gpa = testing.allocator;
    var root_buf: sys.PathBuf = undefined;
    const root = try makeTempDir(&root_buf, "ravine-chk-ready");
    defer cleanupTree(gpa, root);

    var stdin_log_buf: sys.PathBuf = undefined;
    const stdin_log = try sys.pathZ(&stdin_log_buf, "{s}/stdin.sh", .{root});
    var body_buf: [1024]u8 = undefined;
    const body = try std.fmt.bufPrint(&body_buf,
        \\cat > '{s}'
        \\printf 'RAVINE_CHECK_BEGIN\n'
        \\printf 'os=Linux\narch=x86_64\ndistro=Ubuntu 26.04\nhome=/home/me\ndata_dir=/home/me/.local/share/ravine\n'
        \\printf 'kvm_state=ok\ncow_state=ok\ncow_detail=XFS reflink\nlinger_state=on\n'
        \\printf 'ravine_path=\nravine_version=\nservice_active=no\nlib_exists=no\n'
        \\printf 'RAVINE_CHECK_END\n'
    , .{stdin_log});
    var ssh_buf: sys.PathBuf = undefined;
    const fake_ssh = try remote.writeFakeSsh(root, "ssh", body, &ssh_buf);

    var res = try checkServer(gpa, .{
        .ssh_target = "me@gpu-box",
        .local_version = "0.2.0",
        .local_protocol = 9,
        .ssh_path = fake_ssh,
    });
    defer res.deinit(gpa);

    try testing.expectEqual(Outcome.ready, res.outcome);
    try testing.expectEqual(Platform.linux, res.platform);
    try testing.expectEqualStrings("Linux", res.os_name);
    try testing.expectEqualStrings("x86_64", res.arch);
    try testing.expectEqualStrings("Ubuntu 26.04", res.distro);
    try testing.expectEqualStrings("/home/me", res.home_dir);
    try testing.expectEqualStrings("/home/me/.local/share/ravine", res.data_dir);
    try testing.expect(res.kvm_ok);
    try testing.expect(res.cow_ok);
    try testing.expectEqualStrings("XFS reflink", res.cow_detail);
    try testing.expect(res.linger_ok);
    try testing.expectEqual(@as(?[]u8, null), res.installed_version);
    try testing.expectEqual(@as(?[]u8, null), res.root_command);
    try testing.expectEqualStrings("~/.local/lib/ravine/0.2.0/", res.install_paths.lib_dir);
    try testing.expectEqualStrings("~/.local/bin/ravine", res.install_paths.bin_link);
    try testing.expectEqualStrings("~/.config/systemd/user/ravine-engine.service", res.install_paths.service_unit);

    // Verify the exact compile-time constant script was sent on stdin with zero interpolated target.
    const sent = try sys.readFileAlloc(gpa, stdin_log, 64 * 1024);
    defer gpa.free(sent);
    try testing.expectEqualStrings(check_script, sent);
    try testing.expect(std.mem.indexOf(u8, sent, "me@gpu-box") == null);
}

test "checkServer: missing /dev/kvm and linger yields root_needed with exact single command and zero writes" {
    const gpa = testing.allocator;
    var root_buf: sys.PathBuf = undefined;
    const root = try makeTempDir(&root_buf, "ravine-chk-root");
    defer cleanupTree(gpa, root);

    const Runner = struct {
        fn run(idx: usize, w_gpa: std.mem.Allocator, root_dir: [:0]const u8) !void {
            switch (idx) {
                0 => {
                    // Case 1: both kvm and linger missing.
                    const body =
                        \\cat >/dev/null
                        \\printf 'RAVINE_CHECK_BEGIN\nos=Linux\narch=x86_64\ndistro=Ubuntu 26.04\nhome=/home/me\ndata_dir=/home/me/.local/share/ravine\nkvm_state=denied\ncow_state=ok\ncow_detail=XFS reflink\nlinger_state=off\nravine_path=\nravine_version=\nservice_active=no\nlib_exists=no\nRAVINE_CHECK_END\n'
                    ;
                    var ssh_buf: sys.PathBuf = undefined;
                    const fake_ssh = try remote.writeFakeSsh(root_dir, "ssh-both", body, &ssh_buf);
                    var res = try checkServer(w_gpa, .{
                        .ssh_target = "me@gpu-box",
                        .local_version = "0.2.0",
                        .local_protocol = 9,
                        .ssh_path = fake_ssh,
                    });
                    defer res.deinit(w_gpa);
                    try testing.expectEqual(Outcome.root_needed, res.outcome);
                    try testing.expect(!res.kvm_ok);
                    try testing.expect(!res.linger_ok);
                    try testing.expect(res.cow_ok);
                    try testing.expectEqualStrings(
                        "ssh -t me@gpu-box 'sudo usermod -aG kvm $USER && sudo loginctl enable-linger $USER'",
                        res.root_command.?,
                    );
                },
                1 => {
                    // Case 2: only kvm missing.
                    const body =
                        \\cat >/dev/null
                        \\printf 'RAVINE_CHECK_BEGIN\nos=Linux\narch=x86_64\ndistro=Ubuntu 26.04\nhome=/home/me\ndata_dir=/home/me/.local/share/ravine\nkvm_state=denied\ncow_state=ok\ncow_detail=Btrfs\nlinger_state=on\nravine_path=\nravine_version=\nservice_active=no\nlib_exists=no\nRAVINE_CHECK_END\n'
                    ;
                    var ssh_buf: sys.PathBuf = undefined;
                    const fake_ssh = try remote.writeFakeSsh(root_dir, "ssh-kvm", body, &ssh_buf);
                    var res = try checkServer(w_gpa, .{
                        .ssh_target = "me@gpu-box",
                        .local_version = "0.2.0",
                        .local_protocol = 9,
                        .ssh_path = fake_ssh,
                    });
                    defer res.deinit(w_gpa);
                    try testing.expectEqual(Outcome.root_needed, res.outcome);
                    try testing.expectEqualStrings("ssh -t me@gpu-box 'sudo usermod -aG kvm $USER'", res.root_command.?);
                },
                2 => {
                    // Case 3: only linger missing.
                    const body =
                        \\cat >/dev/null
                        \\printf 'RAVINE_CHECK_BEGIN\nos=Linux\narch=x86_64\ndistro=Ubuntu 26.04\nhome=/home/me\ndata_dir=/home/me/.local/share/ravine\nkvm_state=ok\ncow_state=ok\ncow_detail=XFS reflink\nlinger_state=off\nravine_path=\nravine_version=\nservice_active=no\nlib_exists=no\nRAVINE_CHECK_END\n'
                    ;
                    var ssh_buf: sys.PathBuf = undefined;
                    const fake_ssh = try remote.writeFakeSsh(root_dir, "ssh-linger", body, &ssh_buf);
                    var res = try checkServer(w_gpa, .{
                        .ssh_target = "me@gpu-box",
                        .local_version = "0.2.0",
                        .local_protocol = 9,
                        .ssh_path = fake_ssh,
                    });
                    defer res.deinit(w_gpa);
                    try testing.expectEqual(Outcome.root_needed, res.outcome);
                    try testing.expectEqualStrings("ssh -t me@gpu-box 'sudo loginctl enable-linger $USER'", res.root_command.?);
                },
                3 => {
                    // Case 4: ext4 (no CoW) refuses install until CoW passes and names linux-setup-xfs-store.sh.
                    const body =
                        \\cat >/dev/null
                        \\printf 'RAVINE_CHECK_BEGIN\nos=Linux\narch=x86_64\ndistro=Ubuntu 26.04\nhome=/home/me\ndata_dir=/home/me/.local/share/ravine\nkvm_state=ok\ncow_state=no\ncow_detail=ext4 (no reflink)\nlinger_state=on\nravine_path=\nravine_version=\nservice_active=no\nlib_exists=no\nRAVINE_CHECK_END\n'
                    ;
                    var ssh_buf: sys.PathBuf = undefined;
                    const fake_ssh = try remote.writeFakeSsh(root_dir, "ssh-cow", body, &ssh_buf);
                    var res = try checkServer(w_gpa, .{
                        .ssh_target = "me@gpu-box",
                        .local_version = "0.2.0",
                        .local_protocol = 9,
                        .ssh_path = fake_ssh,
                    });
                    defer res.deinit(w_gpa);
                    try testing.expectEqual(Outcome.root_needed, res.outcome);
                    try testing.expect(!res.cow_ok);
                    try testing.expect(std.mem.indexOf(u8, res.cow_detail, "linux-setup-xfs-store.sh") != null);
                    try testing.expect(std.mem.indexOf(u8, res.root_command.?, "linux-setup-xfs-store.sh") != null);
                },
                else => unreachable,
            }
        }
    };
    try runCasesParallel(4, root, Runner.run);
}

test "checkServer: installed, older_installed, newer_installed, Darwin, and unreachable_host" {
    const gpa = testing.allocator;
    var root_buf: sys.PathBuf = undefined;
    const root = try makeTempDir(&root_buf, "ravine-chk-ver");
    defer cleanupTree(gpa, root);

    const Case = struct {
        name: []const u8,
        output: []const u8,
        want: Outcome,
        want_platform: Platform,
        want_ver: ?[]const u8,
    };
    const cases = [_]Case{
        .{
            .name = "same",
            .output = "RAVINE_CHECK_BEGIN\nos=Linux\narch=x86_64\ndistro=Ubuntu 26.04\nhome=/home/me\ndata_dir=/home/me/.local/share/ravine\nkvm_state=ok\ncow_state=ok\ncow_detail=XFS reflink\nlinger_state=on\nravine_path=/home/me/.local/bin/ravine\nravine_version=ravine 0.2.0, protocol 9\nservice_active=yes\nlib_exists=yes\nRAVINE_CHECK_END\n",
            .want = .installed,
            .want_platform = .linux,
            .want_ver = "0.2.0",
        },
        .{
            .name = "older",
            .output = "RAVINE_CHECK_BEGIN\nos=Linux\narch=x86_64\ndistro=Ubuntu 26.04\nhome=/home/me\ndata_dir=/home/me/.local/share/ravine\nkvm_state=ok\ncow_state=ok\ncow_detail=XFS reflink\nlinger_state=on\nravine_path=/home/me/.local/bin/ravine\nravine_version=ravine 0.1.4, protocol 8\nservice_active=yes\nlib_exists=yes\nRAVINE_CHECK_END\n",
            .want = .older_installed,
            .want_platform = .linux,
            .want_ver = "0.1.4",
        },
        .{
            .name = "newer",
            .output = "RAVINE_CHECK_BEGIN\nos=Linux\narch=x86_64\ndistro=Ubuntu 26.04\nhome=/home/me\ndata_dir=/home/me/.local/share/ravine\nkvm_state=ok\ncow_state=ok\ncow_detail=XFS reflink\nlinger_state=on\nravine_path=/home/me/.local/bin/ravine\nravine_version=ravine 0.3.0, protocol 10\nservice_active=yes\nlib_exists=yes\nRAVINE_CHECK_END\n",
            .want = .newer_installed,
            .want_platform = .linux,
            .want_ver = "0.3.0",
        },
        .{
            .name = "mac-installed",
            .output = "RAVINE_CHECK_BEGIN\nos=Darwin\narch=arm64\ndistro=macOS 15.2\nhome=/Users/me\ndata_dir=/Users/me/Library/Application Support/Ravine\nkvm_state=na\ncow_state=na\ncow_detail=\nlinger_state=na\nravine_path=/opt/homebrew/bin/ravine\nravine_version=ravine 0.2.0, protocol 9\nservice_active=no\nlib_exists=no\nRAVINE_CHECK_END\n",
            .want = .installed,
            .want_platform = .mac,
            .want_ver = "0.2.0",
        },
        .{
            .name = "mac-fresh",
            .output = "RAVINE_CHECK_BEGIN\nos=Darwin\narch=arm64\ndistro=macOS 15.2\nhome=/Users/me\ndata_dir=/Users/me/Library/Application Support/Ravine\nkvm_state=na\ncow_state=na\ncow_detail=\nlinger_state=na\nravine_path=\nravine_version=\nservice_active=no\nlib_exists=no\nRAVINE_CHECK_END\n",
            .want = .unsupported_platform,
            .want_platform = .mac,
            .want_ver = null,
        },
    };
    const Ctx = struct { root: [:0]const u8, cases: []const Case };
    const Runner = struct {
        fn run(idx: usize, w_gpa: std.mem.Allocator, ctx: Ctx) !void {
            if (idx < ctx.cases.len) {
                const tc = ctx.cases[idx];
                var body_buf: [1024]u8 = undefined;
                const body = try std.fmt.bufPrint(&body_buf, "cat >/dev/null\nprintf '%s' '{s}'", .{tc.output});
                var ssh_buf: sys.PathBuf = undefined;
                const fake_ssh = try remote.writeFakeSsh(ctx.root, tc.name, body, &ssh_buf);
                var res = try checkServer(w_gpa, .{
                    .ssh_target = "me@devbox",
                    .local_version = "0.2.0",
                    .local_protocol = 9,
                    .ssh_path = fake_ssh,
                });
                defer res.deinit(w_gpa);
                try testing.expectEqual(tc.want, res.outcome);
                try testing.expectEqual(tc.want_platform, res.platform);
                if (tc.want_ver) |wv| {
                    try testing.expectEqualStrings(wv, res.installed_version.?);
                } else {
                    try testing.expectEqual(@as(?[]u8, null), res.installed_version);
                }
            } else {
                // Unreachable server (ssh exit 255).
                var dead_buf: sys.PathBuf = undefined;
                const dead_ssh = try remote.writeFakeSsh(ctx.root, "dead", "exit 255", &dead_buf);
                var unreachable_res = try checkServer(w_gpa, .{
                    .ssh_target = "me@offline",
                    .local_version = "0.2.0",
                    .local_protocol = 9,
                    .ssh_path = dead_ssh,
                });
                defer unreachable_res.deinit(w_gpa);
                try testing.expectEqual(Outcome.unreachable_host, unreachable_res.outcome);
            }
        }
    };
    try runCasesParallel(cases.len + 1, Ctx{ .root = root, .cases = &cases }, Runner.run);
}

test "checkServer executes real POSIX check_script locally without writing any files" {
    const gpa = testing.allocator;
    var root_buf: sys.PathBuf = undefined;
    const root = try makeTempDir(&root_buf, "ravine-chk-realsh");
    defer cleanupTree(gpa, root);

    var fake_home_buf: sys.PathBuf = undefined;
    const fake_home = try sys.pathZ(&fake_home_buf, "{s}/home", .{root});
    try sys.mkdirPrivate(fake_home);

    var body_buf: [512]u8 = undefined;
    const body = try std.fmt.bufPrint(&body_buf, "HOME='{s}'\nexport HOME\nshift\nexec /bin/sh \"$@\"", .{fake_home});
    var ssh_buf: sys.PathBuf = undefined;
    const fake_ssh = try remote.writeFakeSsh(root, "ssh", body, &ssh_buf);

    var res = try checkServer(gpa, .{
        .ssh_target = "me@localcheck",
        .local_version = "0.2.0",
        .local_protocol = 9,
        .ssh_path = fake_ssh,
    });
    defer res.deinit(gpa);

    try testing.expect(res.outcome != .unreachable_host);
    try testing.expectEqualStrings(fake_home, res.home_dir);
    try testing.expect(res.os_name.len > 0);
    try testing.expect(res.arch.len > 0);

    // Strictly read-only: nothing was created inside fake_home.
    const entries = try sys.listDir(gpa, fake_home);
    defer sys.freeNames(gpa, entries);
    try testing.expectEqual(@as(usize, 0), entries.len);
}

const ProgressLog = struct {
    saw_programs: bool = false,
    saw_runtime: bool = false,
    saw_service: bool = false,
    programs_done: u64 = 0,
    programs_total: u64 = 0,
    runtime_done: u64 = 0,
    runtime_total: u64 = 0,
    service_done: u64 = 0,

    fn callback(ctx: ?*anyopaque, phase: InstallPhase, sent: u64, total: u64) void {
        const self: *ProgressLog = @ptrCast(@alignCast(ctx.?));
        switch (phase) {
            .programs => {
                self.saw_programs = true;
                self.programs_done = sent;
                self.programs_total = total;
            },
            .runtime => {
                self.saw_runtime = true;
                self.runtime_done = sent;
                self.runtime_total = total;
            },
            .service => {
                self.saw_service = true;
                self.service_done = sent;
            },
        }
    }
};

test "installServer: verified push transfers all 6 files, checks SHA-256 before chmod +x, writes 3 fixed paths, restarts service, and updates in place" {
    const gpa = testing.allocator;
    var root_buf: sys.PathBuf = undefined;
    const root = try makeTempDir(&root_buf, "ravine-inst-ok");
    defer cleanupTree(gpa, root);

    var bundle_buf: sys.PathBuf = undefined;
    const bundle = try makeFakeBundle(root, &bundle_buf);

    var fake_home_buf: sys.PathBuf = undefined;
    const fake_home = try sys.pathZ(&fake_home_buf, "{s}/home", .{root});
    try sys.mkdirPrivate(fake_home);

    var fake_bin_buf: sys.PathBuf = undefined;
    const fake_bin = try sys.pathZ(&fake_bin_buf, "{s}/bin", .{root});
    try sys.mkdirPrivate(fake_bin);

    var audit_log_buf: sys.PathBuf = undefined;
    const audit_log = try sys.pathZ(&audit_log_buf, "{s}/audit.log", .{root});
    var systemctl_log_buf: sys.PathBuf = undefined;
    const systemctl_log = try sys.pathZ(&systemctl_log_buf, "{s}/systemctl.log", .{root});

    // Fake systemctl recording calls and succeeding.
    var sc_body_buf: [512]u8 = undefined;
    const sc_body = try std.fmt.bufPrint(&sc_body_buf, "#!/bin/sh\necho \"$*\" >> '{s}'\nexit 0\n", .{systemctl_log});
    var sc_path_buf: sys.PathBuf = undefined;
    _ = try writeExecutable(fake_bin, "systemctl", sc_body, &sc_path_buf);

    // Fake sudo that fails loudly if anything ever attempts root.
    var sudo_path_buf: sys.PathBuf = undefined;
    _ = try writeExecutable(fake_bin, "sudo", "#!/bin/sh\necho SUDO_FORBIDDEN >&2\nexit 99\n", &sudo_path_buf);

    // Wrap chmod and shasum/sha256sum to record exact ordering of hash verification vs chmod.
    var chmod_body_buf: [512]u8 = undefined;
    const chmod_body = try std.fmt.bufPrint(&chmod_body_buf, "#!/bin/sh\necho \"CHMOD $*\" >> '{s}'\nif [ -x /bin/chmod ]; then exec /bin/chmod \"$@\"; else exec /usr/bin/chmod \"$@\"; fi\n", .{audit_log});
    var chmod_path_buf: sys.PathBuf = undefined;
    _ = try writeExecutable(fake_bin, "chmod", chmod_body, &chmod_path_buf);

    var shasum_body_buf: [1024]u8 = undefined;
    const shasum_body = try std.fmt.bufPrint(&shasum_body_buf,
        \\#!/bin/sh
        \\echo "HASH $*" >> '{s}'
        \\if [ -x /usr/bin/sha256sum ]; then
        \\  exec /usr/bin/sha256sum "$@"
        \\elif [ -x /sbin/sha256sum ]; then
        \\  exec /sbin/sha256sum "$@"
        \\else
        \\  exec /usr/bin/shasum -a 256 "$@"
        \\fi
        \\
    , .{audit_log});
    var shasum_path_buf: sys.PathBuf = undefined;
    _ = try writeExecutable(fake_bin, "sha256sum", shasum_body, &shasum_path_buf);

    // Fake ssh executing the command in fake_home with fake_bin on PATH.
    var ssh_body_buf: [512]u8 = undefined;
    const ssh_body = try std.fmt.bufPrint(&ssh_body_buf, "HOME='{s}'\nPATH='{s}:/usr/bin:/bin:/sbin'\nexport HOME PATH\nshift\nexec /bin/sh \"$@\"", .{ fake_home, fake_bin });
    var ssh_path_buf: sys.PathBuf = undefined;
    const fake_ssh = try remote.writeFakeSsh(root, "ssh", ssh_body, &ssh_path_buf);

    var progress: ProgressLog = .{};
    var res = try installServer(gpa, .{
        .ssh_target = "me@gpu-box",
        .version = "0.2.0",
        .bundle_dir = bundle,
        .ssh_path = fake_ssh,
        .progress_fn = ProgressLog.callback,
        .progress_ctx = &progress,
    });
    defer res.deinit(gpa);

    try testing.expectEqual(InstallOutcome.ok, res.outcome);
    var want_bin_buf: sys.PathBuf = undefined;
    const want_bin = try sys.pathZ(&want_bin_buf, "{s}/.local/bin/ravine", .{fake_home});
    try testing.expectEqualStrings(want_bin, res.remote_ravine_path.?);
    var want_data_buf: sys.PathBuf = undefined;
    const want_data = try sys.pathZ(&want_data_buf, "{s}/.local/share/ravine", .{fake_home});
    try testing.expectEqualStrings(want_data, res.remote_data_dir.?);

    // Progress callbacks fired for all 3 phases.
    try testing.expect(progress.saw_programs);
    try testing.expect(progress.saw_runtime);
    try testing.expect(progress.saw_service);
    try testing.expectEqual(progress.programs_total, progress.programs_done);
    try testing.expectEqual(progress.runtime_total, progress.runtime_done);
    try testing.expectEqual(@as(u64, 1), progress.service_done);

    // Verify all 6 files in ~/.local/lib/ravine/0.2.0/ with exact modes and contents.
    for (payload_files) |pf| {
        var dst_buf: sys.PathBuf = undefined;
        const dst = try sys.pathZ(&dst_buf, "{s}/.local/lib/ravine/0.2.0/{s}", .{ fake_home, pf.name });
        const st = try sys.stat(dst);
        try testing.expectEqual(sys.Info.Kind.file, st.kind);
        const want_mode: u32 = if (pf.executable) 0o755 else 0o644;
        try testing.expectEqual(want_mode, st.mode & 0o777);

        var src_buf: sys.PathBuf = undefined;
        const src = try sys.pathZ(&src_buf, "{s}/{s}", .{ bundle, pf.name });
        const src_bytes = try sys.readFileAlloc(gpa, src, 4096);
        defer gpa.free(src_bytes);
        const dst_bytes = try sys.readFileAlloc(gpa, dst, 4096);
        defer gpa.free(dst_bytes);
        try testing.expectEqualStrings(src_bytes, dst_bytes);
    }

    // Verify symlink ~/.local/bin/ravine -> ~/.local/lib/ravine/0.2.0/ravine.
    var link_target_buf: [sys.path_max]u8 = undefined;
    const n = c.readlink(want_bin.ptr, &link_target_buf, link_target_buf.len);
    try testing.expect(n > 0);
    var want_target_buf: sys.PathBuf = undefined;
    const want_target = try sys.pathZ(&want_target_buf, "{s}/.local/lib/ravine/0.2.0/ravine", .{fake_home});
    try testing.expectEqualStrings(want_target, link_target_buf[0..@intCast(n)]);

    // Verify systemd unit contains required directives.
    var unit_buf: sys.PathBuf = undefined;
    const unit_path = try sys.pathZ(&unit_buf, "{s}/.config/systemd/user/ravine-engine.service", .{fake_home});
    const unit_text = try sys.readFileAlloc(gpa, unit_path, 8192);
    defer gpa.free(unit_text);
    try testing.expect(std.mem.indexOf(u8, unit_text, "Type=exec") != null);
    try testing.expect(std.mem.indexOf(u8, unit_text, "--systemd-scope") != null);
    try testing.expect(std.mem.indexOf(u8, unit_text, "KillMode=process") != null);
    try testing.expect(std.mem.indexOf(u8, unit_text, "NoNewPrivileges=yes") != null);
    try testing.expect(std.mem.indexOf(u8, unit_text, "UMask=0077") != null);
    try testing.expect(std.mem.indexOf(u8, unit_text, "LimitCORE=0") != null);
    try testing.expect(std.mem.indexOf(u8, unit_text, "%h/.local/lib/ravine/0.2.0/ravine-engine") != null);
    try testing.expect(std.mem.indexOf(u8, unit_text, "--base-disk %h/.local/share/ravine/base/disk.raw") != null);

    // Verify ALL 6 SHA-256 checks occurred strictly BEFORE the first chmod call.
    const audit = try sys.readFileAlloc(gpa, audit_log, 16 * 1024);
    defer gpa.free(audit);
    var hash_count: usize = 0;
    var saw_chmod = false;
    var audit_lines = std.mem.splitScalar(u8, audit, '\n');
    while (audit_lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "HASH ")) {
            try testing.expect(!saw_chmod);
            hash_count += 1;
        } else if (std.mem.startsWith(u8, line, "CHMOD ")) {
            saw_chmod = true;
        }
    }
    try testing.expectEqual(@as(usize, 6), hash_count);
    try testing.expect(saw_chmod);

    // Verify systemctl calls.
    const sc = try sys.readFileAlloc(gpa, systemctl_log, 8192);
    defer gpa.free(sc);
    try testing.expect(std.mem.indexOf(u8, sc, "--user daemon-reload") != null);
    try testing.expect(std.mem.indexOf(u8, sc, "--user enable ravine-engine.service") != null);
    try testing.expect(std.mem.indexOf(u8, sc, "--user restart ravine-engine.service") != null);
    try testing.expect(std.mem.indexOf(u8, sc, "--user is-active --quiet ravine-engine.service") != null);

    // In-place update to 0.3.0 with custom remote_data_dir: leaves 0.2.0 intact while updating link + unit.
    var up = try installServer(gpa, .{
        .ssh_target = "me@gpu-box",
        .remote_data_dir = "/srv/ravine",
        .version = "0.3.0",
        .bundle_dir = bundle,
        .ssh_path = fake_ssh,
    });
    defer up.deinit(gpa);
    try testing.expectEqual(InstallOutcome.ok, up.outcome);
    try testing.expectEqualStrings("/srv/ravine", up.remote_data_dir.?);
    var old_dir_buf: sys.PathBuf = undefined;
    _ = try sys.stat(try sys.pathZ(&old_dir_buf, "{s}/.local/lib/ravine/0.2.0/ravine-helper", .{fake_home}));
    const updated_unit = try sys.readFileAlloc(gpa, unit_path, 8192);
    defer gpa.free(updated_unit);
    try testing.expect(std.mem.indexOf(u8, updated_unit, "--data /srv/ravine") != null);
    try testing.expect(std.mem.indexOf(u8, updated_unit, "--base-disk /srv/ravine/base/disk.raw") != null);
    try testing.expect(std.mem.indexOf(u8, updated_unit, "%h/.local/lib/ravine/0.3.0/ravine-engine") != null);
}

test "installServer: tampered transfer corrupting 1 byte of ravine-helper fails SHA-256 before chmod +x and installs nothing" {
    const gpa = testing.allocator;
    var root_buf: sys.PathBuf = undefined;
    const root = try makeTempDir(&root_buf, "ravine-inst-tamper");
    defer cleanupTree(gpa, root);

    var bundle_buf: sys.PathBuf = undefined;
    const bundle = try makeFakeBundle(root, &bundle_buf);

    var fake_home_buf: sys.PathBuf = undefined;
    const fake_home = try sys.pathZ(&fake_home_buf, "{s}/home", .{root});
    try sys.mkdirPrivate(fake_home);

    var fake_bin_buf: sys.PathBuf = undefined;
    const fake_bin = try sys.pathZ(&fake_bin_buf, "{s}/bin", .{root});
    try sys.mkdirPrivate(fake_bin);

    var chmod_log_buf: sys.PathBuf = undefined;
    const chmod_log = try sys.pathZ(&chmod_log_buf, "{s}/chmod.log", .{root});
    var sc_log_buf: sys.PathBuf = undefined;
    const sc_log = try sys.pathZ(&sc_log_buf, "{s}/sc.log", .{root});

    // Wrapper for chmod that records any invocation.
    var chmod_body_buf: [512]u8 = undefined;
    const chmod_body = try std.fmt.bufPrint(&chmod_body_buf, "#!/bin/sh\necho \"$*\" >> '{s}'\nif [ -x /bin/chmod ]; then exec /bin/chmod \"$@\"; else exec /usr/bin/chmod \"$@\"; fi\n", .{chmod_log});
    var chmod_path_buf: sys.PathBuf = undefined;
    _ = try writeExecutable(fake_bin, "chmod", chmod_body, &chmod_path_buf);

    // Wrapper for systemctl that records any invocation.
    var sc_body_buf: [512]u8 = undefined;
    const sc_body = try std.fmt.bufPrint(&sc_body_buf, "#!/bin/sh\necho \"$*\" >> '{s}'\nexit 0\n", .{sc_log});
    var sc_path_buf: sys.PathBuf = undefined;
    _ = try writeExecutable(fake_bin, "systemctl", sc_body, &sc_path_buf);

    // Wrapper for tar that extracts then flips 1 byte of ravine-helper in flight before hash verification.
    const tar_body =
        \\#!/bin/sh
        \\STAGE=""
        \\prev=""
        \\for arg in "$@"; do
        \\  if [ "$prev" = "-C" ]; then STAGE="$arg"; fi
        \\  prev="$arg"
        \\done
        \\if [ -x /usr/bin/tar ]; then TAR=/usr/bin/tar; else TAR=/bin/tar; fi
        \\"$TAR" "$@" || exit $?
        \\if [ -n "$STAGE" ] && [ -f "$STAGE/ravine-helper" ]; then
        \\  printf 'X' | dd of="$STAGE/ravine-helper" bs=1 seek=0 count=1 conv=notrunc 2>/dev/null
        \\fi
        \\
    ;
    var tar_path_buf: sys.PathBuf = undefined;
    _ = try writeExecutable(fake_bin, "tar", tar_body, &tar_path_buf);

    var ssh_body_buf: [512]u8 = undefined;
    const ssh_body = try std.fmt.bufPrint(&ssh_body_buf, "HOME='{s}'\nPATH='{s}:/usr/bin:/bin:/sbin'\nexport HOME PATH\nshift\nexec /bin/sh \"$@\"", .{ fake_home, fake_bin });
    var ssh_path_buf: sys.PathBuf = undefined;
    const fake_ssh = try remote.writeFakeSsh(root, "ssh", ssh_body, &ssh_path_buf);

    var res = try installServer(gpa, .{
        .ssh_target = "me@gpu-box",
        .version = "0.2.0",
        .bundle_dir = bundle,
        .ssh_path = fake_ssh,
    });
    defer res.deinit(gpa);

    try testing.expectEqual(InstallOutcome.hash_mismatch, res.outcome);
    try testing.expectEqualStrings("ravine-helper", res.failed_file.?);

    // ZERO chmod +x calls and ZERO systemctl calls.
    try testing.expectError(error.NotFound, sys.stat(chmod_log));
    try testing.expectError(error.NotFound, sys.stat(sc_log));

    // NONE of the 3 fixed install paths were created (not even staging dirs left behind).
    var p_buf: sys.PathBuf = undefined;
    try testing.expectError(error.NotFound, sys.stat(try sys.pathZ(&p_buf, "{s}/.local/lib/ravine", .{fake_home})));
    try testing.expectError(error.NotFound, sys.stat(try sys.pathZ(&p_buf, "{s}/.local/bin/ravine", .{fake_home})));
    try testing.expectError(error.NotFound, sys.stat(try sys.pathZ(&p_buf, "{s}/.config/systemd/user/ravine-engine.service", .{fake_home})));
}

test "installServer: failed service start returns service_start_failed with journalctl command" {
    const gpa = testing.allocator;
    var root_buf: sys.PathBuf = undefined;
    const root = try makeTempDir(&root_buf, "ravine-inst-svc");
    defer cleanupTree(gpa, root);

    var bundle_buf: sys.PathBuf = undefined;
    const bundle = try makeFakeBundle(root, &bundle_buf);

    var fake_home_buf: sys.PathBuf = undefined;
    const fake_home = try sys.pathZ(&fake_home_buf, "{s}/home", .{root});
    try sys.mkdirPrivate(fake_home);

    var fake_bin_buf: sys.PathBuf = undefined;
    const fake_bin = try sys.pathZ(&fake_bin_buf, "{s}/bin", .{root});
    try sys.mkdirPrivate(fake_bin);

    // Fake systemctl that fails on is-active.
    const sc_body =
        \\#!/bin/sh
        \\for arg in "$@"; do
        \\  if [ "$arg" = "is-active" ]; then exit 3; fi
        \\done
        \\exit 0
        \\
    ;
    var sc_path_buf: sys.PathBuf = undefined;
    _ = try writeExecutable(fake_bin, "systemctl", sc_body, &sc_path_buf);

    var ssh_body_buf: [512]u8 = undefined;
    const ssh_body = try std.fmt.bufPrint(&ssh_body_buf, "HOME='{s}'\nPATH='{s}:/usr/bin:/bin:/sbin'\nexport HOME PATH\nshift\nexec /bin/sh \"$@\"", .{ fake_home, fake_bin });
    var ssh_path_buf: sys.PathBuf = undefined;
    const fake_ssh = try remote.writeFakeSsh(root, "ssh", ssh_body, &ssh_path_buf);

    var res = try installServer(gpa, .{
        .ssh_target = "me@gpu-box",
        .version = "0.2.0",
        .bundle_dir = bundle,
        .ssh_path = fake_ssh,
    });
    defer res.deinit(gpa);

    try testing.expectEqual(InstallOutcome.service_start_failed, res.outcome);
    try testing.expectEqualStrings("ssh me@gpu-box journalctl --user -u ravine-engine -n 40", res.journal_command.?);
    var want_bin_buf: sys.PathBuf = undefined;
    try testing.expectEqualStrings(try sys.pathZ(&want_bin_buf, "{s}/.local/bin/ravine", .{fake_home}), res.remote_ravine_path.?);
}

test "uninstallServer and uninstallLocal remove only the 3 fixed paths without sudo and keep data dir intact" {
    const gpa = testing.allocator;
    var root_buf: sys.PathBuf = undefined;
    const root = try makeTempDir(&root_buf, "ravine-uninst");
    defer cleanupTree(gpa, root);

    var bundle_buf: sys.PathBuf = undefined;
    const bundle = try makeFakeBundle(root, &bundle_buf);

    const Ctx = struct { root: [:0]const u8, bundle: [:0]const u8 };
    const Runner = struct {
        fn run(idx: usize, w_gpa: std.mem.Allocator, ctx: Ctx) !void {
            var case_dir_buf: sys.PathBuf = undefined;
            const case_dir = try sys.pathZ(&case_dir_buf, "{s}/case-{d}", .{ ctx.root, idx });
            try sys.mkdirPrivate(case_dir);
            var fake_home_buf: sys.PathBuf = undefined;
            const fake_home = try sys.pathZ(&fake_home_buf, "{s}/home", .{case_dir});
            try sys.mkdirPrivate(fake_home);
            var fake_bin_buf: sys.PathBuf = undefined;
            const fake_bin = try sys.pathZ(&fake_bin_buf, "{s}/bin", .{case_dir});
            try sys.mkdirPrivate(fake_bin);
            var sc_log_buf: sys.PathBuf = undefined;
            const sc_log = try sys.pathZ(&sc_log_buf, "{s}/systemctl.log", .{case_dir});
            var sc_body_buf: [512]u8 = undefined;
            const sc_body = try std.fmt.bufPrint(&sc_body_buf, "#!/bin/sh\necho \"$*\" >> '{s}'\nexit 0\n", .{sc_log});
            var sc_path_buf: sys.PathBuf = undefined;
            _ = try writeExecutable(fake_bin, "systemctl", sc_body, &sc_path_buf);
            // Fake sudo fails loudly if invoked.
            var sudo_path_buf: sys.PathBuf = undefined;
            _ = try writeExecutable(fake_bin, "sudo", "#!/bin/sh\necho SUDO_FORBIDDEN >&2\nexit 99\n", &sudo_path_buf);
            var ssh_body_buf: [512]u8 = undefined;
            const ssh_body = try std.fmt.bufPrint(&ssh_body_buf, "HOME='{s}'\nPATH='{s}:/usr/bin:/bin:/sbin'\nexport HOME PATH\nshift\nexec /bin/sh \"$@\"", .{ fake_home, fake_bin });
            var ssh_path_buf: sys.PathBuf = undefined;
            const fake_ssh = try remote.writeFakeSsh(case_dir, "ssh", ssh_body, &ssh_path_buf);

            switch (idx) {
                0 => {
                    // Install Ravine into fake_home, place sentinel, then uninstall over SSH.
                    var inst = try installServer(w_gpa, .{
                        .ssh_target = "me@gpu-box",
                        .version = "0.2.0",
                        .bundle_dir = ctx.bundle,
                        .ssh_path = fake_ssh,
                    });
                    defer inst.deinit(w_gpa);
                    try testing.expectEqual(InstallOutcome.ok, inst.outcome);

                    var share_buf: sys.PathBuf = undefined;
                    try sys.mkdirPrivate(try sys.pathZ(&share_buf, "{s}/.local/share", .{fake_home}));
                    var data_buf: sys.PathBuf = undefined;
                    const data_dir = try sys.pathZ(&data_buf, "{s}/.local/share/ravine", .{fake_home});
                    try sys.mkdirPrivate(data_dir);
                    try writeFixtureFile(data_dir, "sentinel.txt", "keep-computers-and-secrets");

                    var un = try uninstallServer(w_gpa, .{
                        .ssh_target = "me@gpu-box",
                        .ssh_path = fake_ssh,
                    });
                    defer un.deinit(w_gpa);

                    try testing.expectEqual(UninstallOutcome.ok, un.outcome);
                    try testing.expect(un.removed_service);
                    try testing.expect(un.removed_bin);
                    try testing.expect(un.removed_lib);
                    try testing.expectEqualStrings(data_dir, un.kept_data_dir.?);

                    var p_buf: sys.PathBuf = undefined;
                    try testing.expectError(error.NotFound, sys.stat(try sys.pathZ(&p_buf, "{s}/.local/lib/ravine", .{fake_home})));
                    try testing.expectError(error.NotFound, sys.stat(try sys.pathZ(&p_buf, "{s}/.local/bin/ravine", .{fake_home})));
                    try testing.expectError(error.NotFound, sys.stat(try sys.pathZ(&p_buf, "{s}/.config/systemd/user/ravine-engine.service", .{fake_home})));

                    const sentinel = try sys.readFileAlloc(w_gpa, try sys.pathZ(&p_buf, "{s}/sentinel.txt", .{data_dir}), 128);
                    defer w_gpa.free(sentinel);
                    try testing.expectEqualStrings("keep-computers-and-secrets", sentinel);

                    const sc = try sys.readFileAlloc(w_gpa, sc_log, 8192);
                    defer w_gpa.free(sc);
                    try testing.expect(std.mem.indexOf(u8, sc, "--user disable --now ravine-engine.service") != null);
                },
                1 => {
                    // Install and test uninstallLocal directly removing all 3 fixed paths while keeping sentinel.
                    var inst_local = try installServer(w_gpa, .{
                        .ssh_target = "me@gpu-box",
                        .version = "0.2.0",
                        .bundle_dir = ctx.bundle,
                        .ssh_path = fake_ssh,
                    });
                    defer inst_local.deinit(w_gpa);
                    try testing.expectEqual(InstallOutcome.ok, inst_local.outcome);

                    var share_buf: sys.PathBuf = undefined;
                    try sys.mkdirPrivate(try sys.pathZ(&share_buf, "{s}/.local/share", .{fake_home}));
                    var data_buf: sys.PathBuf = undefined;
                    const data_dir = try sys.pathZ(&data_buf, "{s}/.local/share/ravine", .{fake_home});
                    try sys.mkdirPrivate(data_dir);
                    try writeFixtureFile(data_dir, "sentinel.txt", "keep-computers-and-secrets");

                    var un_local_ok = try uninstallLocal(w_gpa, fake_home, null);
                    defer un_local_ok.deinit(w_gpa);
                    try testing.expectEqual(UninstallOutcome.ok, un_local_ok.outcome);
                    try testing.expect(un_local_ok.removed_service);
                    try testing.expect(un_local_ok.removed_bin);
                    try testing.expect(un_local_ok.removed_lib);
                    try testing.expectEqualStrings(data_dir, un_local_ok.kept_data_dir.?);
                    var p_buf: sys.PathBuf = undefined;
                    try testing.expectError(error.NotFound, sys.stat(try sys.pathZ(&p_buf, "{s}/.local/lib/ravine", .{fake_home})));
                    try testing.expectError(error.NotFound, sys.stat(try sys.pathZ(&p_buf, "{s}/.local/bin/ravine", .{fake_home})));
                    try testing.expectError(error.NotFound, sys.stat(try sys.pathZ(&p_buf, "{s}/.config/systemd/user/ravine-engine.service", .{fake_home})));
                    const sentinel = try sys.readFileAlloc(w_gpa, try sys.pathZ(&p_buf, "{s}/sentinel.txt", .{data_dir}), 128);
                    defer w_gpa.free(sentinel);
                    try testing.expectEqualStrings("keep-computers-and-secrets", sentinel);
                },
                2 => {
                    // Safety check: uninstall never deletes an unrelated user file at ~/.local/bin/ravine (both SSH and local).
                    var p_buf: sys.PathBuf = undefined;
                    try sys.mkdirPrivate(try sys.pathZ(&p_buf, "{s}/.local", .{fake_home}));
                    var share_buf: sys.PathBuf = undefined;
                    try sys.mkdirPrivate(try sys.pathZ(&share_buf, "{s}/.local/share", .{fake_home}));
                    var data_buf: sys.PathBuf = undefined;
                    const data_dir = try sys.pathZ(&data_buf, "{s}/.local/share/ravine", .{fake_home});
                    try sys.mkdirPrivate(data_dir);
                    const bin_dir = try sys.pathZ(&p_buf, "{s}/.local/bin", .{fake_home});
                    try sys.mkdirPrivate(bin_dir);
                    try writeFixtureFile(bin_dir, "ravine", "user-script");

                    var un2 = try uninstallServer(w_gpa, .{
                        .ssh_target = "me@gpu-box",
                        .ssh_path = fake_ssh,
                    });
                    defer un2.deinit(w_gpa);
                    try testing.expectEqual(UninstallOutcome.ok, un2.outcome);
                    try testing.expect(!un2.removed_bin);

                    var un_local = try uninstallLocal(w_gpa, fake_home, null);
                    defer un_local.deinit(w_gpa);
                    try testing.expectEqual(UninstallOutcome.ok, un_local.outcome);
                    try testing.expect(!un_local.removed_bin);
                    try testing.expectEqualStrings(data_dir, un_local.kept_data_dir.?);

                    var bin_file_buf: sys.PathBuf = undefined;
                    const kept_user = try sys.readFileAlloc(w_gpa, try sys.pathZ(&bin_file_buf, "{s}/ravine", .{bin_dir}), 64);
                    defer w_gpa.free(kept_user);
                    try testing.expectEqualStrings("user-script", kept_user);
                },
                else => unreachable,
            }
        }
    };
    try runCasesParallel(3, Ctx{ .root = root, .bundle = bundle }, Runner.run);
}

test "installServer refuses regular file, foreign symlink, or traversal symlink at ~/.local/bin/ravine without touching bin or lib" {
    const gpa = testing.allocator;
    var root_buf: sys.PathBuf = undefined;
    const root = try makeTempDir(&root_buf, "ravine-inst-inway");
    defer cleanupTree(gpa, root);

    var bundle_buf: sys.PathBuf = undefined;
    const bundle = try makeFakeBundle(root, &bundle_buf);

    var fake_bin_buf: sys.PathBuf = undefined;
    const fake_bin = try sys.pathZ(&fake_bin_buf, "{s}/bin", .{root});
    try sys.mkdirPrivate(fake_bin);
    var sc_path_buf: sys.PathBuf = undefined;
    _ = try writeExecutable(fake_bin, "systemctl", "#!/bin/sh\nexit 0\n", &sc_path_buf);

    const Ctx = struct { root: [:0]const u8, bundle: [:0]const u8, fake_bin: [:0]const u8 };
    const Runner = struct {
        fn run(idx: usize, w_gpa: std.mem.Allocator, ctx: Ctx) !void {
            var case_dir_buf: sys.PathBuf = undefined;
            const case_dir = try sys.pathZ(&case_dir_buf, "{s}/case-{d}", .{ ctx.root, idx });
            try sys.mkdirPrivate(case_dir);
            var fake_home_buf: sys.PathBuf = undefined;
            const fake_home = try sys.pathZ(&fake_home_buf, "{s}/home", .{case_dir});
            try sys.mkdirPrivate(fake_home);
            var local_buf: sys.PathBuf = undefined;
            try sys.mkdirPrivate(try sys.pathZ(&local_buf, "{s}/.local", .{fake_home}));
            var local_bin_buf: sys.PathBuf = undefined;
            const local_bin = try sys.pathZ(&local_bin_buf, "{s}/.local/bin", .{fake_home});
            try sys.mkdirPrivate(local_bin);

            var ssh_body_buf: [512]u8 = undefined;
            const ssh_body = try std.fmt.bufPrint(&ssh_body_buf, "HOME='{s}'\nPATH='{s}:/usr/bin:/bin:/sbin'\nexport HOME PATH\nshift\nexec /bin/sh \"$@\"", .{ fake_home, ctx.fake_bin });
            var ssh_path_buf: sys.PathBuf = undefined;
            const fake_ssh = try remote.writeFakeSsh(case_dir, "ssh", ssh_body, &ssh_path_buf);

            var bin_ravine_buf: sys.PathBuf = undefined;
            const bin_ravine = try sys.pathZ(&bin_ravine_buf, "{s}/ravine", .{local_bin});
            var lib_ver_buf: sys.PathBuf = undefined;
            const lib_ver = try sys.pathZ(&lib_ver_buf, "{s}/.local/lib/ravine/0.2.0", .{fake_home});
            var lib_root_buf: sys.PathBuf = undefined;
            const lib_root = try sys.pathZ(&lib_root_buf, "{s}/.local/lib/ravine", .{fake_home});

            switch (idx) {
                0 => {
                    // 1. Regular file at ~/.local/bin/ravine: refused with file_in_way, file and lib untouched.
                    try writeFixtureFile(local_bin, "ravine", "user-owned-binary");
                    var res = try installServer(w_gpa, .{
                        .ssh_target = "me@gpu-box",
                        .version = "0.2.0",
                        .bundle_dir = ctx.bundle,
                        .ssh_path = fake_ssh,
                    });
                    defer res.deinit(w_gpa);
                    try testing.expectEqual(InstallOutcome.failed, res.outcome);
                    try testing.expectEqualStrings("file_in_way", res.detail.?);

                    const kept = try sys.readFileAlloc(w_gpa, bin_ravine, 128);
                    defer w_gpa.free(kept);
                    try testing.expectEqualStrings("user-owned-binary", kept);
                    try testing.expectError(error.NotFound, sys.stat(lib_ver));
                    try testing.expectError(error.NotFound, sys.stat(lib_root));
                },
                1 => {
                    // 2. Foreign symlink at ~/.local/bin/ravine (even dangling) with pre-existing lib/0.2.0 sentinel:
                    //    refused with file_in_way, symlink and pre-existing lib/0.2.0 untouched.
                    try testing.expectEqual(@as(c_int, 0), c.symlink("/usr/local/bin/other-ravine", bin_ravine.ptr));
                    var lib_parent_buf: sys.PathBuf = undefined;
                    try sys.mkdirPrivate(try sys.pathZ(&lib_parent_buf, "{s}/.local/lib", .{fake_home}));
                    try sys.mkdirPrivate(lib_root);
                    try sys.mkdirPrivate(lib_ver);
                    try writeFixtureFile(lib_ver, "sentinel", "original-0.2.0");

                    var res = try installServer(w_gpa, .{
                        .ssh_target = "me@gpu-box",
                        .version = "0.2.0",
                        .bundle_dir = ctx.bundle,
                        .ssh_path = fake_ssh,
                    });
                    defer res.deinit(w_gpa);
                    try testing.expectEqual(InstallOutcome.failed, res.outcome);
                    try testing.expectEqualStrings("file_in_way", res.detail.?);

                    var target_buf: [sys.path_max]u8 = undefined;
                    const n = c.readlink(bin_ravine.ptr, &target_buf, target_buf.len);
                    try testing.expect(n > 0);
                    try testing.expectEqualStrings("/usr/local/bin/other-ravine", target_buf[0..@intCast(n)]);

                    var sen_buf: sys.PathBuf = undefined;
                    const sen = try sys.readFileAlloc(w_gpa, try sys.pathZ(&sen_buf, "{s}/sentinel", .{lib_ver}), 64);
                    defer w_gpa.free(sen);
                    try testing.expectEqualStrings("original-0.2.0", sen);
                },
                2 => {
                    // 3. Symlink under ~/.local/lib/ravine/ containing `..` traversal: refused with file_in_way.
                    var trav_buf: sys.PathBuf = undefined;
                    const trav_target = try sys.pathZ(&trav_buf, "{s}/.local/lib/ravine/../../evil", .{fake_home});
                    try testing.expectEqual(@as(c_int, 0), c.symlink(trav_target.ptr, bin_ravine.ptr));
                    var lib_parent_buf: sys.PathBuf = undefined;
                    try sys.mkdirPrivate(try sys.pathZ(&lib_parent_buf, "{s}/.local/lib", .{fake_home}));
                    try sys.mkdirPrivate(lib_root);
                    try sys.mkdirPrivate(lib_ver);
                    try writeFixtureFile(lib_ver, "sentinel", "original-0.2.0");

                    var res = try installServer(w_gpa, .{
                        .ssh_target = "me@gpu-box",
                        .version = "0.2.0",
                        .bundle_dir = ctx.bundle,
                        .ssh_path = fake_ssh,
                    });
                    defer res.deinit(w_gpa);
                    try testing.expectEqual(InstallOutcome.failed, res.outcome);
                    try testing.expectEqualStrings("file_in_way", res.detail.?);

                    var target_buf: [sys.path_max]u8 = undefined;
                    const n = c.readlink(bin_ravine.ptr, &target_buf, target_buf.len);
                    try testing.expect(n > 0);
                    try testing.expectEqualStrings(trav_target, target_buf[0..@intCast(n)]);

                    var sen_buf: sys.PathBuf = undefined;
                    const sen = try sys.readFileAlloc(w_gpa, try sys.pathZ(&sen_buf, "{s}/sentinel", .{lib_ver}), 64);
                    defer w_gpa.free(sen);
                    try testing.expectEqualStrings("original-0.2.0", sen);
                },
                3 => {
                    // 4. Contrast: Ravine-owned symlink under ~/.local/lib/ravine/ is updated cleanly.
                    var own_buf: sys.PathBuf = undefined;
                    const own_target = try sys.pathZ(&own_buf, "{s}/.local/lib/ravine/0.1.0/ravine", .{fake_home});
                    try testing.expectEqual(@as(c_int, 0), c.symlink(own_target.ptr, bin_ravine.ptr));

                    var res = try installServer(w_gpa, .{
                        .ssh_target = "me@gpu-box",
                        .version = "0.2.0",
                        .bundle_dir = ctx.bundle,
                        .ssh_path = fake_ssh,
                    });
                    defer res.deinit(w_gpa);
                    try testing.expectEqual(InstallOutcome.ok, res.outcome);
                },
                else => unreachable,
            }
        }
    };
    try runCasesParallel(4, Ctx{ .root = root, .bundle = bundle, .fake_bin = fake_bin }, Runner.run);
}

test "installServer preserves RAVINE_ERR detail received while awaiting RAVINE_READY or RAVINE_STREAM" {
    const gpa = testing.allocator;
    var root_buf: sys.PathBuf = undefined;
    const root = try makeTempDir(&root_buf, "ravine-inst-err");
    defer cleanupTree(gpa, root);

    var bundle_buf: sys.PathBuf = undefined;
    const bundle = try makeFakeBundle(root, &bundle_buf);

    const Ctx = struct { root: [:0]const u8, bundle: [:0]const u8 };
    const Runner = struct {
        fn run(idx: usize, w_gpa: std.mem.Allocator, ctx: Ctx) !void {
            switch (idx) {
                0 => {
                    // 1. Early RAVINE_ERR before RAVINE_READY.
                    var ready_ssh_buf: sys.PathBuf = undefined;
                    const ready_ssh = try remote.writeFakeSsh(ctx.root, "ssh-err-ready", "printf 'RAVINE_ERR missing_args\\n'\nexit 1", &ready_ssh_buf);
                    var res = try installServer(w_gpa, .{
                        .ssh_target = "me@gpu-box",
                        .version = "0.2.0",
                        .bundle_dir = ctx.bundle,
                        .ssh_path = ready_ssh,
                    });
                    defer res.deinit(w_gpa);
                    try testing.expectEqual(InstallOutcome.failed, res.outcome);
                    try testing.expectEqualStrings("missing_args", res.detail.?);
                },
                1 => {
                    // 2. RAVINE_ERR while awaiting RAVINE_STREAM (after RAVINE_READY).
                    const stream_body =
                        \\printf 'RAVINE_READY\n'
                        \\while IFS= read -r line; do
                        \\  if [ "$line" = "END" ]; then break; fi
                        \\done
                        \\printf 'RAVINE_ERR bad_manifest\n'
                        \\exit 1
                    ;
                    var stream_ssh_buf: sys.PathBuf = undefined;
                    const stream_ssh = try remote.writeFakeSsh(ctx.root, "ssh-err-stream", stream_body, &stream_ssh_buf);
                    var res = try installServer(w_gpa, .{
                        .ssh_target = "me@gpu-box",
                        .version = "0.2.0",
                        .bundle_dir = ctx.bundle,
                        .ssh_path = stream_ssh,
                    });
                    defer res.deinit(w_gpa);
                    try testing.expectEqual(InstallOutcome.failed, res.outcome);
                    try testing.expectEqualStrings("bad_manifest", res.detail.?);
                },
                else => unreachable,
            }
        }
    };
    try runCasesParallel(2, Ctx{ .root = root, .bundle = bundle }, Runner.run);
}

test "LineReader drains overlong line until newline so trailing text cannot spoof next marker" {
    var pipe_fds: [2]sys.Fd = undefined;
    try testing.expectEqual(@as(c_int, 0), c.pipe(&pipe_fds));
    defer sys.close(pipe_fds[0]);
    const writer = try std.Thread.spawn(.{}, struct {
        fn run(fd: sys.Fd) void {
            defer sys.close(fd);
            const pad: [5000]u8 = @splat('x');
            sys.writeAll(fd, &pad) catch return;
            sys.writeAll(fd, "RAVINE_OK\nREAL_NEXT\n") catch return;
        }
    }.run, .{pipe_fds[1]});
    defer writer.join();
    var reader: LineReader = .{};
    const first = reader.nextLine(pipe_fds[0]).?;
    try testing.expectEqual(@as(usize, 4096), first.len);
    // The trailing "RAVINE_OK" was part of the overlong line and must have been drained, not returned.
    const second = reader.nextLine(pipe_fds[0]).?;
    try testing.expectEqualStrings("REAL_NEXT", second);
    try testing.expect(reader.nextLine(pipe_fds[0]) == null);
}
