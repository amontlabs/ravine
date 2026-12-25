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

/// Whether `v` is a version an install can name a directory by: 1 to 64 bytes of `[0-9A-Za-z._-]`, no
/// `..`, no `/`, and not starting with `-` or `.` so no remote tool reads it as a flag or hidden path.
pub fn validVersion(v: []const u8) bool {
    if (v.len == 0 or v.len > version_max) return false;
    if (v[0] == '-' or v[0] == '.') return false;
    if (std.mem.indexOf(u8, v, "..") != null) return false;
    for (v) |ch| {
        if (!(std.ascii.isAlphanumeric(ch) or ch == '.' or ch == '_' or ch == '-')) return false;
    }
    return true;
}

/// The most bytes read of a version that a server reports.
const reported_max = 160;

/// Whether `v` can be a version that a server reports: what SemVer allows, `+build` too, and any other
/// word of those characters. It names no directory here, so no more is asked of it.
fn validReported(v: []const u8) bool {
    if (v.len == 0 or v.len > reported_max or !std.ascii.isAlphanumeric(v[0])) return false;
    for (v) |ch| {
        if (!(std.ascii.isAlphanumeric(ch) or std.mem.indexOfScalar(u8, "._-+", ch) != null)) return false;
    }
    return true;
}

/// Parsed semantic version (`major.minor.patch`, optional `-prerelease`), its numbers as they are
/// written: a build's date and time is past any integer.
pub const Semver = struct {
    core: [3][]const u8,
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

    if (!isDigits(maj_s) or !isDigits(min_s) or !isDigits(pat_s)) return null;
    return .{ .core = .{ maj_s, min_s, pat_s }, .pre = pre };
}

fn parseUnsignedDecimal(s: []const u8) ?u32 {
    if (!isDigits(s)) return null;
    return std.fmt.parseInt(u32, s, 10) catch null;
}

fn isDigits(s: []const u8) bool {
    for (s) |ch| {
        if (!std.ascii.isDigit(ch)) return false;
    }
    return s.len > 0;
}

/// The order of two numbers of any size: the longer is the larger, and of one length the text tells.
fn orderNumbers(a: []const u8, b: []const u8) std.math.Order {
    const an = std.mem.trimStart(u8, a, "0");
    const bn = std.mem.trimStart(u8, b, "0");
    return if (an.len != bn.len) std.math.order(an.len, bn.len) else std.mem.order(u8, an, bn);
}

/// Compares two semantic version strings numerically. Returns null if either is not valid semver.
pub fn compareSemver(a_text: []const u8, b_text: []const u8) ?std.math.Order {
    const a = parseSemver(a_text) orelse return null;
    const b = parseSemver(b_text) orelse return null;
    for (a.core, b.core) |an, bn| {
        const ord = orderNumbers(an, bn);
        if (ord != .eq) return ord;
    }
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
        const a_number = isDigits(ap.?);
        const b_number = isDigits(bp.?);
        if (a_number and b_number) {
            const ord = orderNumbers(ap.?, bp.?);
            if (ord != .eq) return ord;
        } else if (a_number) {
            return .lt;
        } else if (b_number) {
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

    fn relationTo(self: ParsedVersion, mine: Release) VersionRelation {
        if (self.protocol) |spoken| {
            if (spoken > mine.protocol) return .newer;
            if (spoken < mine.min_protocol) return .older;
        }
        if (compareSemver(self.version, mine.version)) |order| {
            if (order != .eq) return if (order == .lt) .older else .newer;
        } else if (!std.mem.eql(u8, self.version, mine.version) and self.protocol == null) return .older;
        return if (self.protocol != null and self.protocol.? < mine.protocol) .older else .same;
    }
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

    if (!validReported(ver_part)) return null;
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
    /// The data directory of an install with the options of this check.
    data_dir: []u8 = &.{},
    kvm_ok: bool = false,
    kvm_detail: []u8 = &.{},
    cow_ok: bool = false,
    cow_detail: []u8 = &.{},
    linger_ok: bool = false,
    linger_detail: []u8 = &.{},
    /// The release of the engine the service starts, or when that tells none, or the first `ravine` in
    /// the path is the newer of the two, of that one.
    installed_version: ?[]u8 = null,
    installed_protocol: ?u16 = null,
    /// Where the `ravine` of that release is.
    installed_ravine_path: ?[]u8 = null,
    service_active: bool = false,
    /// Whether the engine the service starts told its release. When it did not, what is installed is
    /// no ground to update the server: what runs there can be a newer one.
    tells_running_engine: bool = true,
    /// Whether an install refuses this server as `Reason.engine_unknown`.
    engine_unknown: bool = false,
    /// What an install says as it refuses it so, or for a drop-in that names the engine, or for its data
    /// directory; null when it does not, or first ends an install that was cut.
    refusal: ?[]u8 = null,
    /// Whether the engine the service starts has the data directory asked for, or with none asked for
    /// one that it can keep. True when no such engine is known.
    serves_data_dir: bool = true,
    /// The data directory of the service, when none was asked for and it is not the default one: an
    /// install keeps it, and the server is reached by it.
    kept_data_dir: ?[]u8 = null,
    /// The data directory of the service, when another was asked for: an install takes the server off
    /// it, and its computers stay there and are no longer listed.
    left_data_dir: ?[]u8 = null,
    /// How the server's release stands to this machine's; null when it has none, or an engine runs
    /// there that does not tell its own.
    relation: ?VersionRelation = null,
    /// An install was cut there, and the next one ends it or puts back what ran before: until then an
    /// `installed` or `newer_installed` server is said to be `older_installed`, so that one comes.
    cut_install: bool = false,
    lib_dir_exists: bool = false,
    /// What root runs before an install, for `root_needed`; null when no command would do.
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
        if (self.refusal) |s| gpa.free(s);
        if (self.kept_data_dir) |s| gpa.free(s);
        if (self.left_data_dir) |s| gpa.free(s);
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
    /// The data directory that takes the place of the one the server's service has. With none given the
    /// service keeps its own, and one that has none is given the default one.
    remote_data_dir: ?[]const u8 = null,
    /// Whether the service keeps its own also when one is given, which is then for a server that has none.
    keeps_data: bool = false,
    version: []const u8,
    bundle_dir: []const u8,
    /// The wire protocols this machine speaks: they and `version` judge what the server has.
    local_protocol: u16,
    min_protocol: u16 = 8,
    /// Whether the files are put there again when the server runs this release already: a build from
    /// source keeps its version.
    replace_same: bool = false,
    ssh_path: []const u8 = remote.ssh_default,
    connect_timeout_s: u16 = 10,
    progress_fn: ?ProgressFn = null,
    progress_ctx: ?*anyopaque = null,
    limits: InstallLimits = .{},
};

/// How long an install waits on its server. Nothing else the server says renews these: only the
/// step it is waited for ends a wait, or for the files, the server taking more of them.
pub const InstallLimits = struct {
    /// Until the script is ready; null for the connection's own time and 20 s, as for the check.
    ready_ms: ?u32 = null,
    /// For the server to take more of what it is sent, and to ask for the files once it has their
    /// hashes.
    stall_ms: u32 = 60 * 1000,
    /// Once it has them all, for each step it says it took. The longest is the service's restart,
    /// which may take its `TimeoutStopSec` to stop and as long to start.
    finish_ms: u32 = 300 * 1000,
};

/// The detail of an install whose server was waited for longer than its limits.
pub const timed_out_detail = "the server stopped answering";
/// The detail of one whose server had all the files, and did not say how it ended.
pub const unfinished_detail = "the server stopped answering before it said how the install ended: it may still be finishing there, and running this again is safe";

/// The detail of one refused over an engine whose release cannot be read, which runs, or is stopped.
const engine_unknown_stopped_detail = "Which release ravine-engine.service starts on this server could not be read, so nothing was installed. If it is older than {s}, remove ~/.config/systemd/user/ravine-engine.service there, then run this again. The computers and their data are kept.";
const engine_unknown_detail = "ravine-engine.service runs on this server, and which release it starts could not be read, so nothing was installed. If it is older than {s}, stop it there with systemctl --user stop ravine-engine.service, then run this again.";

/// The detail of one refused over the data directory of the service, which no command can be given.
const data_unusable_detail = "The data folder of ravine-engine.service on this server is {s}, and Ravine can use only an absolute path of letters, digits, ., _, - and /. Nothing was installed. Give the data folder to use instead, then run this again: the computers of that one stay on disk and are no longer listed.";

/// What follows the path of a drop-in that has the service start an engine of its own.
const drop_in_detail = " on this server names the engine that ravine-engine.service starts, so a new release would not run there. Nothing was installed. Take its ExecStart out, run systemctl --user daemon-reload there, then run this again.";

pub const InstallOutcome = enum {
    ok,
    hash_mismatch,
    service_start_failed,
    unreachable_host,
    /// The server had all the files, or was putting back what ran before, and did not say how it
    /// ended: it may still be finishing, or be done.
    unfinished,
    failed,
};

/// Why an install did not do what it was asked, by a name a caller can tell it by. `detail` says it
/// in a sentence.
pub const Reason = enum {
    /// The server has a newer release than this one: nothing was installed.
    newer_installed,
    /// Which release the service starts there cannot be read, a drop-in names its engine, or its data
    /// directory is one that no command can be given: nothing was installed.
    engine_unknown,
    /// The server has another release than the one seen before the files were sent: nothing was
    /// installed.
    changed_meanwhile,
    /// Another install or uninstall kept the lock for longer than one is waited for: nothing changed.
    busy,
    /// The server has no `flock`, or one that does not work: nothing was installed.
    no_flock,
    /// The user's systemd does not answer there: nothing was installed.
    no_systemd,
    /// The files are not those of the release they are installed as, or do not run there: nothing was
    /// installed.
    wrong_files,
    /// Something no install made is where the link to `ravine` goes: nothing was installed.
    file_in_way,
    /// The server's disk, or this user's part of it, has no room left: nothing was installed.
    disk_full,
    /// The archive of the files did not unpack there: nothing was installed.
    tar_failed,
    /// The list of the files did not get there whole: nothing was installed.
    bad_manifest,
    /// The script does not know the home folder there, or the release: nothing was changed.
    missing_args,
    /// The engine did not start, and the release from before runs again.
    went_back,
    /// The engine did not start, and no other runs.
    none_runs,
    /// The user's systemd did not do a step of the install. The release from before runs on, or the
    /// next install ends this one.
    systemd_failed,
    /// The engine of an install, this one or one that was cut before it, runs and does not answer yet.
    still_starting,
    /// See `InstallOutcome.unfinished`.
    unfinished,
    /// The server stopped answering while what ran before this install, or before one that was cut,
    /// was put back.
    putting_back,

    /// What is said of it when nothing more is known. The script says these words too, or a sentence
    /// of its own that names the releases, and that one can be lost on its way.
    pub fn sentence(self: Reason) []const u8 {
        return switch (self) {
            .newer_installed => "This server runs a newer Ravine than this machine, so nothing was installed. Update Ravine on this Mac.",
            .engine_unknown => "Which release ravine-engine.service starts on this server could not be read, so nothing was installed.",
            .changed_meanwhile => "Another Mac changed Ravine on this server while the files were sent, so nothing was installed. Run this again.",
            .busy => "Another install or uninstall is still finishing on this server. Nothing was changed. Try again in a few minutes.",
            .no_flock => "The program flock, of the package util-linux, is missing on this server or does not work, and only it keeps two installs apart. Nothing was installed. Install it, then run this again.",
            .no_systemd => "The systemd of this user (systemctl --user) does not answer on this server, so Ravine could not start its engine. Nothing was installed. Sign in to the server as this user so that systemctl --user status answers, then run this again.",
            .wrong_files => "The files sent are not those of this release, or do not run on this server. Nothing was installed.",
            .file_in_way => "A file that no install of Ravine made is at ~/.local/bin/ravine on this server, so nothing was installed. Move or remove it, then run this again.",
            .disk_full => "The disk of this server is full, so nothing was installed. Free some space there, then run this again.",
            .tar_failed => "The files could not be unpacked on this server, so nothing was installed. Look there for free disk space, and for whether this user may write in ~/.local. Then run this again.",
            .bad_manifest => "The list of the files did not reach this server whole, so nothing was installed. Run this again.",
            .missing_args => "The home folder of this user is not known on this server, so nothing was changed. Set HOME there, then run this again.",
            .went_back => "Ravine did not start on this server, so what ran before runs there again.",
            .none_runs => "Ravine did not start on this server, and no other release runs there now. The computers and their data are kept.",
            .systemd_failed => "The systemd of this user did not do as asked on this server, so the install is not finished. Look there at systemctl --user status, then run this again.",
            .still_starting => "Ravine is on this server and its engine started, but it does not answer yet. " ++ way_out,
            .unfinished => unfinished_detail,
            .putting_back => "The server stopped answering while what ran there before was being put back, after an install that did not start or was cut. This server goes on with it. Check it again in a few minutes.",
        };
    }

    /// What to do about an engine that runs and does not answer.
    const way_out = "Check again in a few minutes. If it still does not answer, install a newer release, or uninstall Ravine there and set it up again: the computers and their data are kept.";

    /// The branches of a shell's `case` that leave in SAID the sentence of each.
    const branches: []const u8 = blk: {
        @setEvalBranchQuota(20_000);
        var text: []const u8 = "";
        for (std.enums.values(Reason)) |reason| {
            // Else the shell would read more in it than words.
            if (std.mem.indexOfAny(u8, reason.sentence(), "\"$`\\") != null) @compileError(@tagName(reason));
            text = text ++ "      " ++ @tagName(reason) ++ ") SAID=\"" ++ reason.sentence() ++ "\" ;;\n";
        }
        break :blk text;
    };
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
    /// The data directory that the service had before and keeps, by which the server is reached: empty
    /// for the default one. Null when it had none, or the one asked for took its place.
    kept_data_dir: ?[]u8 = null,
    failed_file: ?[]u8 = null,
    journal_command: ?[]u8 = null,
    detail: ?[]u8 = null,
    reason: ?Reason = null,
    /// The release the server has instead, when the reason is about one.
    found_version: ?[]u8 = null,

    pub fn deinit(self: *InstallResult, gpa: std.mem.Allocator) void {
        if (self.found_version) |s| gpa.free(s);
        if (self.remote_ravine_path) |s| gpa.free(s);
        if (self.remote_data_dir) |s| gpa.free(s);
        if (self.kept_data_dir) |s| gpa.free(s);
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
    /// The whole session's time: the service is stopped first, and systemd waits for it for as
    /// long as its `TimeoutStopSec`.
    limit_ms: u32 = 180 * 1000,
};

pub const UninstallOutcome = enum {
    ok,
    unreachable_host,
    failed,
};

pub const UninstallError = error{
    /// What is at a place on the way to the data directory could not be told: nothing was removed.
    DataUnknown,
    /// An install is still finishing: nothing was removed.
    InstallRunning,
    /// The engine still runs, or holds its data directory: nothing was removed.
    EngineRunning,
    /// Whether the engine still runs could not be told: nothing was removed.
    EngineUnknown,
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
    /// Why it failed, in the server's own words; null when it said nothing of it.
    detail: ?[]u8 = null,
    /// `busy` and `no_flock` alone have a name.
    reason: ?Reason = null,

    pub fn deinit(self: *UninstallResult, gpa: std.mem.Allocator) void {
        if (self.detail) |s| gpa.free(s);
        if (self.kept_data_dir) |s| gpa.free(s);
    }
};

// ---------------------------------------------------------------------------------------------
// Compile-time constant POSIX remote scripts (ZERO interpolated user input, ZERO sudo, ZERO network)
// ---------------------------------------------------------------------------------------------

/// What both scripts ask of the releases a server has: the one whose engine `ravine-engine.service`
/// starts, and the one of the first `ravine` in its path. The two can differ.
const release_lib: []const u8 =
    \\  # Runs $@ with nothing to read, and for at most 10 s where the server can tell the time of one.
    \\  limited() {
    \\    if command -v timeout >/dev/null 2>&1; then timeout 10 "$@" </dev/null; else "$@" </dev/null; fi
    \\  }
    \\  # What systemd says of ravine-engine.service, asked for with the options $@, and once more when it
    \\  # fails to say.
    \\  show_service() {
    \\    if ! command -v systemctl >/dev/null 2>&1; then return 1; fi
    \\    systemctl --user show "$@" ravine-engine.service 2>/dev/null && return 0
    \\    sleep 1
    \\    systemctl --user show "$@" ravine-engine.service 2>/dev/null
    \\  }
    \\  # Leaves in DROP_IN the first drop-in of the service that names an engine: the one of the unit is then
    \\  # not what runs. One that systemd has not read yet counts too.
    \\  see_drop_in() {
    \\    DROP_IN=""
    \\    for drop_in in "$HOME/.config/systemd/user/ravine-engine.service.d"/*.conf $(show_service -p DropInPaths --value); do
    \\      if [ -f "$drop_in" ] && grep -q '^[[:blank:]]*ExecStart=' "$drop_in" 2>/dev/null; then DROP_IN="$drop_in"; return; fi
    \\    done
    \\  }
    \\  # The first line of what it reads: $1 bytes of it at most, each one `|` or not printable made `?`.
    \\  one_line() { head -n 1 | tr -d '\n' | LC_ALL=C tr -c ' -{}~' '?' | head -c "$1"; }
    \\  # Prints where the `ravine` beside the engine of ravine-engine.service is, byte for byte, as it is
    \\  # what is run. Whoever prints it for the Mac cleans it. Then comes what that `ravine` says of
    \\  # its release: nothing when no service is set up, or it does not say which engine it starts. The
    \\  # engine is the program `ExecStart` runs, or the one that `nice`, `env`, `sudo`, `systemd-run`, or
    \\  # the `exec` of an `sh -c` that does nothing else, runs in its place. A path anywhere else can be
    \\  # an argument, or lie in a container. The file is named `ravine-engine` and is a binary: a script
    \\  # of that name can start any engine.
    \\  read_served() (
    \\    set -f
    \\    named() {
    \\      if [ -z "$engine" ]; then engine="$1"; elif [ "$engine" != "$1" ]; then several=1; fi
    \\    }
    \\    # The words after a starter, up to the program it runs. A word that is neither an option, the
    \\    # value of one, a variable nor that program leaves the engine unknown.
    \\    follow() {
    \\      starter="$1"; shift
    \\      while [ $# -gt 0 ]; do
    \\        case "$1" in
    \\          -*)
    \\            case "$starter$1" in
    \\              # On another machine, or under another root, the path is not this one's.
    \\              sudo-R*|sudo--chroot*|sudo-h*|sudo--host*) return ;;
    \\              systemd-run-H*|systemd-run--host*|systemd-run-M*|systemd-run--machine*) return ;;
    \\              systemd-run-pRoot[DI]*=*|systemd-run--property=Root[DI]*=*) return ;;
    \\              systemd-run-p|systemd-run--property) case "$2" in Root[DI]*=*) return ;; esac; shift ;;
    \\              # Options whose value is the next word.
    \\              nice-n|nice--adjustment|env-u|env--unset|env-C|env--chdir) shift ;;
    \\              sudo-[ugpCDTrtU]|sudo--user|sudo--group|sudo--prompt|sudo--close-from|sudo--chdir) shift ;;
    \\              sudo--command-timeout|sudo--role|sudo--type|sudo--other-user) shift ;;
    \\              systemd-run-[uE]|systemd-run--unit|systemd-run--setenv) shift ;;
    \\              systemd-run--slice|systemd-run--description|systemd-run--uid|systemd-run--gid) shift ;;
    \\              systemd-run--nice|systemd-run--working-directory|systemd-run--service-type) shift ;;
    \\            esac
    \\            ;;
    \\          /*/ravine-engine) named "$1"; return ;;
    \\          nice|/*/nice|env|/*/env|sudo|/*/sudo|systemd-run|/*/systemd-run) starter="${1##*/}" ;;
    \\          [A-Za-z_]*=*) case "$starter" in env|sudo) ;; *) return ;; esac ;;
    \\          *) return ;;
    \\        esac
    \\        [ $# -gt 0 ] && shift
    \\      done
    \\    }
    \\    show_service -p ExecStart --value | {
    \\      engine=""
    \\      several=""
    \\      while IFS= read -r line; do
    \\        program=${line#*path=}
    \\        program=${program%% ;*}
    \\        words=${line#*argv\[\]=}
    \\        words=${words%% ; ignore_errors=*}
    \\        case "${program##*/}" in
    \\          ravine-engine) named "$program" ;;
    \\          nice|env|sudo|systemd-run) set -- $words; [ $# -gt 0 ] && shift; follow "${program##*/}" "$@" ;;
    \\          sh|bash|dash)
    \\            case "$words" in *[\;\|\&\`]*) continue ;; esac
    \\            set -- $words
    \\            if [ "$2" = -c ] && [ "$3" = exec ]; then shift 3; follow exec "$@"; fi
    \\            ;;
    \\        esac
    \\      done
    \\      if [ -z "$engine" ] || [ -n "$several" ]; then exit; fi
    \\      real=$(readlink -f "$engine" 2>/dev/null || true)
    \\      case "$real" in *"$NL"*) exit ;; /*/ravine-engine) ;; *) exit ;; esac
    \\      if [ "$(head -c 4 "$real" 2>/dev/null | od -An -tx1 | tr -d ' \n')" != 7f454c46 ]; then exit; fi
    \\      printf '%s\n' "${real%/*}/ravine"
    \\      limited "${real%/*}/ravine" --version 2>/dev/null | one_line 200
    \\    }
    \\  )
    \\  # Leaves both in SERVED_PATH and SERVED. SERVED_AT is where a client reaches that `ravine`: the
    \\  # link an install puts in ~/.local/bin when it leads there, as an update has it lead to the next
    \\  # one, and else the file.
    \\  see_served() {
    \\    SERVED=$(read_served)
    \\    SERVED_PATH=${SERVED%%"$NL"*}
    \\    case "$SERVED" in *"$NL"*) SERVED=${SERVED#*"$NL"} ;; *) SERVED="" ;; esac
    \\    SERVED_AT="$SERVED_PATH"
    \\    if [ -n "$SERVED_PATH" ] && one_place "$SERVED_PATH" "${HOME%/}/.local/bin/ravine"; then SERVED_AT="${HOME%/}/.local/bin/ravine"; fi
    \\  }
    \\  # Whether the paths $1 and $2 lead to one place.
    \\  one_place() {
    \\    [ "$1" = "$2" ] || [ "$(readlink -f "$1" 2>/dev/null || printf 1)" = "$(readlink -f "$2" 2>/dev/null || printf 2)" ]
    \\  }
    \\  # Leaves in ITS_DATA the data directory of the engine the service starts: the one its unit names, and
    \\  # else the default one. KNOWN is whether it starts one that is known here, though its files can be
    \\  # gone: OWN_DATA is then that directory when it is not the default one, and SAME_DATA whether it is $1.
    \\  see_data() {
    \\    ITS_DATA=$(show_service -p ExecStart -p Environment --value)
    \\    KNOWN=no
    \\    if [ -n "$SERVED_PATH" ]; then KNOWN=yes; fi
    \\    case "$ITS_DATA" in *"/ravine-engine ; argv[]="*) KNOWN=yes ;; esac
    \\    DEFAULT_DATA="${HOME%/}/.local/share/ravine"
    \\    # A path with a space in it is read whole: cut there, it would be another directory.
    \\    case "$ITS_DATA" in
    \\      *" --data "*) ITS_DATA=${ITS_DATA#*" --data "}; ITS_DATA=${ITS_DATA%%" --"*}; ITS_DATA=${ITS_DATA%%" ; "*} ;;
    \\      *'"RAVINE_DATA=/'*) ITS_DATA=${ITS_DATA#*RAVINE_DATA=}; ITS_DATA=${ITS_DATA%%'"'*} ;;
    \\      *RAVINE_DATA=/*) ITS_DATA=${ITS_DATA#*RAVINE_DATA=}; ITS_DATA=${ITS_DATA%%" "*}; ITS_DATA=${ITS_DATA%%"$NL"*} ;;
    \\      *) ITS_DATA="$DEFAULT_DATA" ;;
    \\    esac
    \\    OWN_DATA=""
    \\    SAME_DATA=yes
    \\    if [ "$KNOWN" = yes ]; then
    \\      if ! one_place "$ITS_DATA" "$DEFAULT_DATA"; then OWN_DATA="$ITS_DATA"; fi
    \\      if [ -n "$1" ] && ! one_place "$ITS_DATA" "$1"; then SAME_DATA=no; fi
    \\    fi
    \\  }
    \\  # Leaves in FOUND_PATH the first `ravine` in the path, and in FOUND what it says of its release.
    \\  see_found() {
    \\    FOUND_PATH=""
    \\    FOUND=""
    \\    if [ -f "$HOME/.local/bin/ravine" ] && [ -x "$HOME/.local/bin/ravine" ]; then
    \\      FOUND_PATH="$HOME/.local/bin/ravine"
    \\    else
    \\      found_bin=$(command -v ravine 2>/dev/null || true)
    \\      if [ -n "$found_bin" ] && [ -f "$found_bin" ] && [ -x "$found_bin" ]; then
    \\        FOUND_PATH="$found_bin"
    \\      elif [ "$(uname -s 2>/dev/null)" = "Darwin" ]; then
    \\        for cand in /opt/homebrew/bin/ravine /usr/local/bin/ravine /Applications/Ravine.app/Contents/Helpers/ravine; do
    \\          if [ -f "$cand" ] && [ -x "$cand" ]; then
    \\            FOUND_PATH="$cand"
    \\            break
    \\          fi
    \\        done
    \\      fi
    \\    fi
    \\    if [ -n "$FOUND_PATH" ]; then FOUND=$(limited "$FOUND_PATH" --version 2>/dev/null | one_line 200); fi
    \\  }
    \\
;

pub const check_script: []const u8 =
    \\{
    \\  NL='
    \\'
    \\
++ release_lib ++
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
    \\  see_found
    \\  see_served
    \\  see_data "$DATA_ARG"
    \\  see_drop_in
    \\  # With none asked for it is the one an install keeps.
    \\  if [ -n "$DATA_ARG" ]; then
    \\    data_dir="$DATA_ARG"
    \\  elif [ -n "$OWN_DATA" ]; then
    \\    data_dir="$OWN_DATA"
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
    \\  service_active="no"
    \\  if command -v systemctl >/dev/null 2>&1; then
    \\    if systemctl --user is-active --quiet ravine-engine.service 2>/dev/null; then
    \\      service_active="yes"
    \\    fi
    \\  fi
    \\  # An install under way has the lock: without it, its mark is that of one that was cut.
    \\  cut="no"
    \\  if [ -d "$HOME/.local/lib/.ravine-before" ]; then
    \\    cut="yes"
    \\    lock="$HOME/.local/lib/.ravine-install.lock"
    \\    if [ -f "$lock" ] && [ -r "$lock" ] && command -v flock >/dev/null 2>&1; then
    \\      HELD=0
    \\      flock -n -s 8 8<"$lock" 2>/dev/null || HELD=$?
    \\      if [ "$HELD" -eq 1 ]; then cut="no"; fi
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
    \\  printf 'ravine_path=%s\n' "$FOUND_PATH"
    \\  printf 'ravine_version=%s\n' "$FOUND"
    \\  printf 'served_path=%s\n' "$(printf '%s\n' "$SERVED_AT" | one_line 4000)"
    \\  printf 'served_version=%s\n' "$SERVED"
    \\  printf 'same_data=%s\n' "$SAME_DATA"
    \\  printf 'own_data=%s\n' "$OWN_DATA"
    \\  printf 'drop_in=%s\n' "$(printf '%s\n' "$DROP_IN" | one_line 1000)"
    \\  printf 'service_active=%s\n' "$service_active"
    \\  printf 'lib_exists=%s\n' "$lib_exists"
    \\  printf 'cut=%s\n' "$cut"
    \\  printf 'RAVINE_CHECK_END\n'
    \\  exit 0
    \\}
    \\
;

/// What the scripts that change a server begin with. One rule holds for all they remove: what is not
/// known for sure to be an install's own is left there, and what cannot be told ends the script
/// before it removes anything.
const script_head: []const u8 =
    \\{
    \\  umask 077
    \\  # What a tool says is read below.
    \\  LC_ALL=C
    \\  export LC_ALL
    \\  NL='
    \\'
    \\  cleanup_stage() { :; }
    \\  # Ends the script with the sentence $1, and the name of the reason when `refuse` left one. What it
    \\  # made goes first: once nobody reads, the first word said ends it.
    \\  REASON=""
    \\  stop() {
    \\    cleanup_stage
    \\    if [ -n "$REASON" ]; then printf 'RAVINE_WHY %s\n' "$REASON"; fi
    \\    printf 'RAVINE_ERR %s\n' "$1"
    \\    exit 1
    \\  }
    \\  # Stops for the reason named $1, which the sentence $2 says, or without one its own.
    \\  refuse() {
    \\    REASON="$1"
    \\    SAID="${2:-}"
    \\    if [ -n "$SAID" ]; then stop "$SAID"; fi
    \\    case "$1" in
    \\
++ Reason.branches ++
    \\    esac
    \\    stop "$SAID"
    \\  }
    \\  case "$HOME" in ''|*"$NL"*) refuse missing_args ;; esac
    \\  # Leaves in OUT the path $1 with one slash wherever it has several.
    \\  squeeze() {
    \\    OUT="$1"
    \\    while :; do
    \\      case "$OUT" in *//*) OUT="${OUT%%//*}/${OUT#*//}" ;; *) return ;; esac
    \\    done
    \\  }
    \\  squeeze "$HOME"
    \\  HOME_CLEAN=${OUT%/}
    \\  LIB="$HOME_CLEAN/.local/lib/ravine"
    \\  # Held on descriptor 9 by the one install or uninstall that changes what is there. It is no lock
    \\  # of the programs' directory, which may be the data directory: an engine holds that one's.
    \\  LOCK="$HOME_CLEAN/.local/lib/.ravine-install.lock"
    \\  # Takes it until this script ends, waiting as the options $@ of flock say.
    \\  take_lock() {
    \\    if [ -L "$LOCK" ] || { [ -e "$LOCK" ] && [ ! -f "$LOCK" ]; }; then stop "$LOCK is in the way"; fi
    \\    if ! true 2>/dev/null >>"$LOCK"; then stop "$LOCK could not be opened"; fi
    \\    exec 9>>"$LOCK"
    \\    flock "$@" 9
    \\  }
    \\  # Has what it is given on the disk, or everything, where a file cannot be named.
    \\  flush() { sync "$@" 2>/dev/null || sync; }
    \\  # The mark of an install that is under way, or was cut: a directory with the unit it puts in place
    \\  # and its link, `tried` and `tried-link`; those they replace, `unit` and `link`, when there are
    \\  # some; `elsewhere`, when the service was one whose unit is in another place; and `started`, once the
    \\  # new one was. It goes once an engine answers.
    \\  KEPT="$HOME_CLEAN/.local/lib/.ravine-before"
    \\  # Whether $1 is the number of a process of this user that is no more.
    \\  is_gone() {
    \\    case "$1" in ''|0*|*[!0-9]*) return 1 ;; esac
    \\    ! kill -0 "$1" 2>/dev/null
    \\  }
    \\  # Removes what is left of such a mark under another name, and of what was to take its place. With $1
    \\  # `gone`, only that of processes that are: without the lock, another install may be at it.
    \\  clear_kept() {
    \\    for left in "$HOME_CLEAN/.config/systemd/user/.ravine-engine.service.tmp."* "$HOME_CLEAN/.local/bin/.ravine.tmp."*; do
    \\      if [ "${1:-}" = gone ] && ! is_gone "${left##*.}"; then continue; fi
    \\      if [ -f "$left" ] || [ -L "$left" ]; then rm -f "$left"; fi
    \\    done
    \\    for left in "$KEPT".*; do
    \\      if [ ! -d "$left" ] || [ -L "$left" ]; then continue; fi
    \\      if [ "${1:-}" = gone ] && ! is_gone "${left##*.}"; then continue; fi
    \\      for file in tried tried-link unit link elsewhere started; do rm -f "$left/$file" "$left/$file.new"; done
    \\      rmdir "$left" 2>/dev/null || true
    \\    done
    \\  }
    \\  # It is whole until it is gone.
    \\  drop_kept() {
    \\    clear_kept
    \\    if [ -d "$KEPT" ] && mv "$KEPT" "$KEPT.$$"; then flush "$HOME_CLEAN/.local/lib"; fi
    \\    clear_kept
    \\  }
    \\  # What it starts does not keep the lock.
    \\  service() { systemctl --user "$@" 9>&-; }
    \\  # Whether the link $1 leads into the programs' directory, with no `..` that leaves it.
    \\  leads_in() {
    \\    squeeze "$(readlink "$1" 2>/dev/null || true)"
    \\    case "$OUT" in
    \\      *"/.."|*"/../"*) return 1 ;;
    \\      "$LIB/"*) return 0 ;;
    \\    esac
    \\    return 1
    \\  }
    \\  # Goes along the path $1 as the system does, each link on the way followed: adds each place it
    \\  # passes to ROUTE, one a line, and leaves in AT the one it ends at. Where nothing is, the path
    \\  # goes on as it is given. Stops when what is at a place cannot be told.
    \\  follow() {
    \\    REST="$1"
    \\    AT=""
    \\    LINKS=0
    \\    while [ -n "$REST" ]; do
    \\      NAME=${REST%%/*}
    \\      case "$REST" in */*) REST=${REST#*/} ;; *) REST="" ;; esac
    \\      case "$NAME" in
    \\        ''|.) continue ;;
    \\        ..) AT=${AT%/*}; continue ;;
    \\      esac
    \\      AT="$AT/$NAME"
    \\      ROUTE="$ROUTE$AT$NL"
    \\      if [ -L "$AT" ]; then
    \\        LINKS=$((LINKS + 1))
    \\        TO=$(readlink "$AT" 2>/dev/null && printf x)
    \\        TO=${TO%"${NL}x"}
    \\        if [ "$LINKS" -gt 40 ]; then TO=""; fi
    \\        case "$TO" in
    \\          ''|*"$NL"*) stop "the link $AT could not be followed, so nothing was removed" ;;
    \\          /*) AT="" ;;
    \\          *) AT=${AT%/*} ;;
    \\        esac
    \\        REST="$TO/$REST"
    \\      elif [ ! -e "$AT" ]; then
    \\        if WHY=$(ls -d "$AT" 2>&1); then WHY=""; fi
    \\        case "$WHY" in
    \\          *": No such file or directory") ;;
    \\          *) stop "what is at $AT could not be told, so nothing was removed" ;;
    \\        esac
    \\        if [ -n "$REST" ]; then AT="$AT/$REST"; fi
    \\        return
    \\      fi
    \\    done
    \\  }
    \\  BIN="$HOME_CLEAN/.local/bin/ravine"
    \\  UNIT_DIR="$HOME_CLEAN/.config/systemd/user"
    \\  UNIT="$UNIT_DIR/ravine-engine.service"
    \\  # Finds where the programs' directory, the link to them and the unit are, in LIB_REAL, BIN_REAL
    \\  # and UNIT_REAL, and every place on the way to the data directory $1, in ROUTE.
    \\  look() {
    \\    ROUTE=""
    \\    follow "$LIB"
    \\    LIB_REAL="$AT"
    \\    follow "$HOME_CLEAN/.local/bin"
    \\    BIN_REAL="$AT/ravine"
    \\    follow "$UNIT_DIR"
    \\    UNIT_REAL="$AT/ravine-engine.service"
    \\    ROUTE=""
    \\    follow "$1"
    \\  }
    \\  # Removes from the directory $1 every file an install puts in one of its own, and the directory
    \\  # when nothing else is in it. The engine goes last: a version's directory is known by it.
    \\  take_files() {
    \\    for file in ravine ravine-helper libkrun.so gvproxy vmlinux .manifest ravine-engine; do
    \\      if [ -d "$1/$file" ] && [ ! -L "$1/$file" ]; then continue; fi
    \\      rm -f "$1/$file" || return 1
    \\    done
    \\    rmdir "$1" 2>/dev/null || true
    \\  }
    \\  # Whether the directory $1 holds nothing but such files.
    \\  only_files() {
    \\    for file in "$1"/* "$1"/.*; do
    \\      case "${file##*/}" in .|..) continue ;; esac
    \\      if [ ! -e "$file" ] && [ ! -L "$file" ]; then continue; fi
    \\      case "${file##*/}" in
    \\        ravine|ravine-engine|ravine-helper|libkrun.so|gvproxy|vmlinux|.manifest) ;;
    \\        *) return 1 ;;
    \\      esac
    \\      if [ ! -f "$file" ] || [ -L "$file" ]; then return 1; fi
    \\    done
    \\  }
    \\  # Whether $1 is a directory of the programs' directory that an install names
    \\  # $2<version>-<process>, and no link. Leaves the version in LEFT, and the process in OF.
    \\  is_named() {
    \\    LEFT=${1#"$2"}
    \\    case "$LEFT" in *-*) ;; *) return 1 ;; esac
    \\    OF=${LEFT##*-}
    \\    LEFT=${LEFT%-*}
    \\    case "$OF" in ''|0*|*[!0-9]*) return 1 ;; esac
    \\    case "$LEFT" in ''|[.-]*|*..*|*[!0-9A-Za-z._-]*) return 1 ;; esac
    \\    [ -d "$LIB/$1" ] && [ ! -L "$LIB/$1" ]
    \\  }
    \\  # Whether it is one an install left, its process being no more, and not on the way to the data.
    \\  is_left() {
    \\    is_named "$1" "$2" && ! on_route "/$1" && ! kill -0 "$OF" 2>/dev/null
    \\  }
    \\  # Whether it is one of an install that still runs. A process that has the number of one that is no
    \\  # more is told from it by the words an install is run with. An install's directory is .staging-
    \\  # until it has all its files and .ready- from then on, when it may end with nobody connected.
    \\  is_under_way() {
    \\    if ! is_named "$1" "$2" || ! kill -0 "$OF" 2>/dev/null; then return 1; fi
    \\    if [ ! -r "/proc/$OF/cmdline" ]; then return 0; fi
    \\    case "$(tr '\0' ' ' <"/proc/$OF/cmdline")" in *"-s -- $LEFT "*) return 0 ;; esac
    \\    return 1
    \\  }
    \\  # Removes what installs left under the name $1, when nothing else is in it.
    \\  clear_left() {
    \\    for left in "$LIB/$1"*; do
    \\      if is_left "${left##*/}" "$1" && only_files "$left" && take_files "$left"; then REMOVED_LIB=1; fi
    \\    done
    \\  }
    \\  # Whether the way to the data directory goes through the place $1, or ends there.
    \\  passes() {
    \\    case "$NL$ROUTE" in *"$NL$1$NL"*|*"$NL$1/"*) return 0 ;; esac
    \\    return 1
    \\  }
    \\  # The same of $1 of the programs' directory.
    \\  on_route() { passes "$LIB_REAL$1"; }
    \\
;

pub const install_script: []const u8 = script_head ++ release_lib ++
    \\  # Says $1. Once nobody reads it, nothing is said any more: bash keeps what it could not write,
    \\  # and would write it into the output of a later command that this script reads.
    \\  say() { printf '%s\n' "$1" 2>/dev/null || { exec >/dev/null; printf '\n'; }; }
    \\  step() { say RAVINE_STEP; }
    \\  # Whether the engine with the data in $2 does what the `ravine` at $1 asks of it.
    \\  answers() { limited "$1" --host local --data "$2" computers list >/dev/null 2>&1 9>&-; }
    \\  # Looks at the releases this server has and says them, with whether the engine the service starts
    \\  # has the data directory this install is asked for. The Mac judges them, as no version is compared
    \\  # here but for being the same text.
    \\  see() {
    \\    see_main
    \\    ACTIVE=no
    \\    if service is-active --quiet ravine-engine.service 2>/dev/null; then ACTIVE=yes; fi
    \\    see_served 9>&-
    \\    see_found 9>&-
    \\    see_data "$DATA_DIR" 9>&-
    \\    # One that says nothing any more told nothing of the service: no release may be judged by that.
    \\    if [ -z "$(show_service -p ActiveState 9>&-)" ]; then refuse no_systemd; fi
    \\    # All that is told is of one engine, the one the service names: another can run in its place, where
    \\    # an install was cut before its restart.
    \\    ANSWERS=no
    \\    if [ "$ACTIVE" = yes ] && [ -n "$SERVED" ]; then
    \\      whose "${SERVED_PATH%/ravine}/ravine-engine"
    \\      if [ "$ITS" != no ] && answers "$SERVED_PATH" "$ITS_DATA"; then ANSWERS=yes; fi
    \\    fi
    \\    say "RAVINE_AT $(printf '%s\n' "$SERVED_AT" | one_line 4000)"
    \\    SETTLED=yes
    \\    if [ -d "$KEPT" ]; then SETTLED=no; fi
    \\    say "RAVINE_SEEN $ACTIVE|$SETTLED|$ANSWERS|$SAME_DATA|$SERVED|$FOUND"
    \\  }
    \\  # The directory of the programs' one that the unit $1 starts its engine from, in NAMED, and its
    \\  # version, in RELEASE; nothing for a unit that is no install's.
    \\  named_by() {
    \\    NAMED=$(sed -n 's|^ExecStart=%h/\.local/lib/ravine/\([^/ ]*\)/ravine-engine .*|\1|p' "$1" 2>/dev/null | head -n 1)
    \\    RELEASE=${NAMED%%"~"*}
    \\  }
    \\  # Leaves the state of the service in SUB, and its process in MAIN: nothing when systemd does not
    \\  # say. LAST is the last process it told of.
    \\  LAST=""
    \\  see_main() {
    \\    SUB=""
    \\    MAIN=""
    \\    SHOWN=$(show_service -p SubState -p MainPID 9>&-)
    \\    for shown in $SHOWN; do
    \\      case "$shown" in SubState=*) SUB=${shown#*=} ;; MainPID=*) MAIN=${shown#*=} ;; esac
    \\    done
    \\    case "$MAIN" in ''|0) ;; *) LAST="$MAIN" ;; esac
    \\  }
    \\  # Prints the program that the process $1 was started as, when it is known.
    \\  program_of() {
    \\    if [ -r /proc/self/cmdline ]; then
    \\      tr '\0' '\n' 2>/dev/null <"/proc/$1/cmdline" | head -n 1
    \\    else
    \\      # It prints the letters of the language it is told only.
    \\      LC_ALL=en_US.UTF-8 ps -o args= -p "$1" 2>/dev/null | sed 's/ -.*//'
    \\    fi
    \\  }
    \\  # Leaves in ITS whether the process of the service runs the engine $1: `yes`; `no`, for another
    \\  # engine; nothing when it is none yet, or one that something else runs for it, as `sudo` does.
    \\  whose() {
    \\    ITS=""
    \\    case "$MAIN" in ''|0) return ;; esac
    \\    PROGRAM=$(program_of "$MAIN")
    \\    case "$PROGRAM" in
    \\      */ravine-engine) if one_place "$PROGRAM" "$1"; then ITS=yes; else ITS=no; fi ;;
    \\    esac
    \\  }
    \\  # Of the programs it reads, one a line, prints the engines of the programs' directory.
    \\  installed_engines() {
    \\    while IFS= read -r at; do
    \\      case "$at" in "$LIB/"*/ravine-engine|"$LIB_REAL/"*/ravine-engine) printf '%s\n' "$at" ;; esac
    \\    done
    \\  }
    \\  # Leaves in AT the engine that runs, by its process and not by what systemd says, and in RUNS its
    \\  # release: nothing when none is found, or it does not tell.
    \\  still_runs() {
    \\    RUNS=""
    \\    AT=""
    \\    if [ -n "$LAST" ] && kill -0 "$LAST" 2>/dev/null; then AT=$(program_of "$LAST"); fi
    \\    case "$AT" in
    \\      */ravine-engine) ;;
    \\      *)
    \\        if [ -r /proc/self/cmdline ]; then ALL=$(cat /proc/[0-9]*/cmdline 2>/dev/null | tr '\0' '\n'); else ALL=$(ps -A -o args= 2>/dev/null | sed 's/ -.*//'); fi
    \\        AT=$(printf '%s\n' "$ALL" | installed_engines | head -n 1)
    \\        if [ -z "$AT" ]; then return; fi
    \\        ;;
    \\    esac
    \\    RUNS=$(limited "${AT%/*}/ravine" --version 2>/dev/null 9>&- | one_line 200)
    \\    RUNS=${RUNS#ravine }
    \\    RUNS=${RUNS%%,*}
    \\  }
    \\  # Starts what the unit in place names, and waits for its engine. With $1 `look`, one that runs
    \\  # already is only waited for. With $2 `must`, it is this start that has the service enabled. Leaves
    \\  # in STATE what came of it: `answers`; `ended`, when it did not start, or ended since; `slow`, when
    \\  # it did neither for two minutes; `refused`, when systemd did not do the step STEP, or says nothing
    \\  # any more. MAY_RUN then tells whether the engine may have been started all the same. It is that
    \\  # unit's engine that answers, and not another in its place: systemd starts the one from before when
    \\  # it could not read the unit again.
    \\  start_engine() {
    \\    STATE=refused
    \\    MAY_RUN=no
    \\    STEP=daemon-reload
    \\    step
    \\    service daemon-reload >/dev/null 2>&1 || return 0
    \\    STEP=enable
    \\    step
    \\    if ! service enable ravine-engine.service >/dev/null 2>&1 && [ "$2" = must ]; then return 0; fi
    \\    step
    \\    named_by "$UNIT"
    \\    see_served 9>&-
    \\    see_data "$DATA_DIR" 9>&-
    \\    ASKED="$SERVED_PATH"
    \\    if [ -n "$NAMED" ]; then ASKED="$LIB/$NAMED/ravine"; fi
    \\    OWN="${ASKED%/ravine}/ravine-engine"
    \\    if [ ! -f "$ASKED" ]; then ASKED=""; fi
    \\    see_main
    \\    whose "$OWN"
    \\    if [ "$1" != look ] || [ "$SUB" != running ] || [ "$ITS" = no ]; then
    \\      step
    \\      STEP=restart
    \\      RAN="$MAIN"
    \\      if [ -z "$RAN" ]; then RAN="$LAST"; fi
    \\      # Many starts within a few seconds are else refused, whatever unit they were of.
    \\      service reset-failed ravine-engine.service >/dev/null 2>&1 || true
    \\      if ! service restart ravine-engine.service >/dev/null 2>&1; then
    \\        # It fails too for an engine that cannot start. Then the one from before is gone, and the
    \\        # service is `failed`, or about to be started again; `dead` is one that was not started.
    \\        see_main
    \\        case "$RAN" in ''|0) ;; *) if kill -0 "$RAN" 2>/dev/null; then return 0; fi ;; esac
    \\        case "$SUB" in dead) return 0 ;; '') MAY_RUN=yes; return 0 ;; esac
    \\      fi
    \\      see_main
    \\    fi
    \\    MAY_RUN=yes
    \\    if cmp -s "$UNIT" "$KEPT/tried"; then true 2>/dev/null >"$KEPT/started" || true; fi
    \\    step
    \\    FIRST="$MAIN"
    \\    TURN=0
    \\    SILENT=0
    \\    # One that was waited for already is only asked.
    \\    LIMIT=120
    \\    if [ "$WAITED" = "$NAMED|$MAIN" ]; then LIMIT=1; fi
    \\    while [ "$TURN" -lt "$LIMIT" ]; do
    \\      case "$SUB" in
    \\        failed*|dead*|auto-restart*|stop*|final*|exited|condition) STATE=ended; return 0 ;;
    \\        '')
    \\          SILENT=$((SILENT + 1))
    \\          if [ "$SILENT" -ge 5 ]; then STEP=show; return 0; fi
    \\          ;;
    \\        *)
    \\          SILENT=0
    \\          if [ -z "$FIRST" ]; then FIRST="$MAIN"; fi
    \\          if [ "$MAIN" = 0 ] || [ "$MAIN" != "$FIRST" ]; then STATE=ended; return 0; fi
    \\          ;;
    \\      esac
    \\      whose "$OWN"
    \\      if [ "$ITS" = no ]; then STATE=ended; return 0; fi
    \\      # An engine of the person's own may be run by something else.
    \\      if [ -z "$NAMED" ]; then ITS=yes; fi
    \\      if [ -z "$SUB" ] || [ -z "$ITS" ]; then
    \\        :
    \\      elif [ -z "$ASKED" ]; then
    \\        # An engine of the person's own, with no `ravine` beside it, answers by going on.
    \\        if [ "$TURN" -ge 5 ]; then STATE=answers; return 0; fi
    \\      else
    \\        ASK=0
    \\        BEGAN=$(date +%s)
    \\        answers "$ASKED" "$ITS_DATA" || ASK=$?
    \\        if [ "$ASK" -eq 0 ]; then STATE=answers; return 0; fi
    \\        # The time it was asked counts: ten seconds at most, whatever a clock that was set says.
    \\        TOOK=$(($(date +%s) - BEGAN))
    \\        if [ "$ASK" -eq 124 ] || [ "$TOOK" -gt 10 ]; then TOOK=10; fi
    \\        if [ "$TOOK" -gt 0 ]; then TURN=$((TURN + TOOK)); fi
    \\      fi
    \\      TURN=$((TURN + 1))
    \\      sleep 1
    \\      see_main
    \\    done
    \\    STATE=slow
    \\  }
    \\  copy() { if [ -L "$1" ]; then ln -s "$(readlink "$1")" "$2"; else cp -p "$1" "$2"; fi; }
    \\  # Whether $1 and $2 are the same link, or files with the same in them.
    \\  same() {
    \\    if [ -L "$1" ] || [ -L "$2" ]; then [ -L "$1" ] && [ -L "$2" ] && [ "$(readlink "$1")" = "$(readlink "$2")" ]; else cmp -s "$1" "$2"; fi
    \\  }
    \\  # Puts $1 at $2, whole and on the disk, by way of $3.
    \\  put() {
    \\    if same "$1" "$2"; then return 0; fi
    \\    rm -f "$3"
    \\    if ! copy "$1" "$3"; then rm -f "$3"; return 1; fi
    \\    if [ ! -L "$3" ]; then flush "$3"; fi
    \\    mv -f "$3" "$2" || { rm -f "$3"; return 1; }
    \\  }
    \\  # Puts the unit $1 and the link $2 of the mark in place. Where there was no link, none stays.
    \\  place() {
    \\    put "$KEPT/$1" "$UNIT" "$UNIT_DIR/.ravine-engine.service.tmp.$$" || return 1
    \\    flush "$UNIT_DIR"
    \\    place_link "$2"
    \\  }
    \\  place_link() {
    \\    if [ -L "$KEPT/$1" ]; then
    \\      put "$KEPT/$1" "$BIN" "$HOME_CLEAN/.local/bin/.ravine.tmp.$$" || return 1
    \\    elif [ -L "$BIN" ] && leads_in "$BIN"; then
    \\      rm -f "$BIN" || return 1
    \\    fi
    \\    flush "$HOME_CLEAN/.local/bin"
    \\  }
    \\  # Whether the mark has something to go back to.
    \\  has_before() { [ -e "$KEPT/unit" ] || [ -L "$KEPT/unit" ] || [ -e "$KEPT/elsewhere" ]; }
    \\  # Puts what was there before in place. A unit elsewhere counts again once none is in this place.
    \\  place_before() {
    \\    if [ ! -e "$KEPT/elsewhere" ]; then place unit link; return; fi
    \\    rm -f "$UNIT" || return 1
    \\    flush "$UNIT_DIR"
    \\    place_link link
    \\  }
    \\  # Has what ran before the install of the mark run again, started as $1 says. Leaves in WENT `back`
    \\  # when it does. When it does not, or there was none, nothing runs: `none`. The new unit is then in
    \\  # place again, as it may start once what it lacks is there, and the one before may never, with data
    \\  # the new one wrote. `cut`: a step could not be done, and the next install does it. The unit from
    \\  # before is then the one in place, unless it could not be written.
    \\  go_back() {
    \\    WENT=none
    \\    STATE=""
    \\    if ! has_before; then return 0; fi
    \\    WENT=cut
    \\    say RAVINE_BACK
    \\    place_before || return 0
    \\    start_engine "$1"
    \\    case "$STATE" in
    \\      refused) return 0 ;;
    \\      ended)
    \\        place tried tried-link || return 0
    \\        service daemon-reload >/dev/null 2>&1 || true
    \\        service restart ravine-engine.service >/dev/null 2>&1 || true
    \\        WENT=none
    \\        ;;
    \\      *) WENT=back ;;
    \\    esac
    \\    drop_kept
    \\  }
    \\  # Stops as systemd did not do the step $1 for the install of $2, and says what runs.
    \\  systemd_failed() {
    \\    still_runs
    \\    DID_NOT="The systemd of this user did not do as asked on this server (systemctl --user $1 failed), so"
    \\    if [ "$WENT" = back ]; then refuse systemd_failed "$DID_NOT Ravine $2 was not installed. ${RUNS:-What ran before} runs there as before."; fi
    \\    THEN="Look there at systemctl --user status, then run this again."
    \\    if [ -n "$AT" ]; then refuse systemd_failed "$DID_NOT the install of Ravine $2 is not finished. ${RUNS:-Another engine} runs there now. $THEN"; fi
    \\    refuse systemd_failed "$DID_NOT the install of Ravine $2 is not finished, and no engine is known to run there. The computers and their data are kept. $THEN"
    \\  }
    \\  still_starting() {
++ "\n    WAY_OUT=\"" ++ Reason.way_out ++ "\"\n" ++
    \\    refuse still_starting "Ravine $1 is on this server and its engine started, but it does not answer yet. $WAY_OUT"
    \\  }
    \\  # Ends what an install that was cut began, with the lock: its engine answers, or what ran before
    \\  # does. The mark of a first one whose engine does not start stays, as nothing can go back. So does
    \\  # any mark, and the unit in place, when systemd does not do as asked: the engine of that unit may
    \\  # have answered since it was cut, and then nothing older may take its place.
    \\  WAITED=""
    \\  # Whether the unit in place is the one from before.
    \\  is_before() { same "$UNIT" "$KEPT/unit" || { [ -e "$KEPT/elsewhere" ] && [ ! -e "$UNIT" ] && [ ! -L "$UNIT" ]; }; }
    \\  # Whether the engine of the new unit runs all the same. Systemd can still have had that unit, and then
    \\  # whatever starts the service, which need be no install, starts it: it may have answered. The unit in
    \\  # place is read first, so that nothing starts the new one once this has looked.
    \\  new_one_runs() {
    \\    if ! is_before || ! service daemon-reload >/dev/null 2>&1; then return 1; fi
    \\    named_by "$KEPT/unit"
    \\    FORMER="$NAMED"
    \\    named_by "$KEPT/tried"
    \\    see_main
    \\    whose "$LIB/$NAMED/ravine-engine"
    \\    if [ "$ITS" != yes ] || [ "$NAMED" = "$FORMER" ]; then return 1; fi
    \\    true 2>/dev/null >"$KEPT/started" || true
    \\  }
    \\  settle() {
    \\    WENT=""
    \\    if same "$UNIT" "$KEPT/tried" || new_one_runs; then
    \\      # It may have been cut before its unit was on the disk, or its link was there.
    \\      flush "$UNIT"
    \\      place tried tried-link || stop "the link to the programs could not be written, so the install that was cut on this server could not be ended"
    \\      if [ -e "$KEPT/started" ]; then start_engine look; else start_engine restart must; fi
    \\      case "$STATE" in
    \\        answers) drop_kept ;;
    \\        slow)
    \\          # Another release may be a newer one, and then it takes the place of this one: the Mac judges
    \\          # it by what it is told next.
    \\          if [ "$RELEASE" = "$VER" ]; then still_starting "$RELEASE"; fi
    \\          WAITED="$NAMED|$MAIN"
    \\          ;;
    \\        refused) systemd_failed "$STEP" "$RELEASE" ;;
    \\        *) go_back restart ;;
    \\      esac
    \\    elif is_before; then
    \\      go_back look
    \\    else
    \\      # An uninstall, or somebody, took its unit away.
    \\      drop_kept
    \\    fi
    \\    if [ "$WENT" = cut ] && [ "$STATE" = refused ]; then
    \\      named_by "$KEPT/tried"
    \\      systemd_failed "$STEP" "$RELEASE"
    \\    fi
    \\  }
    \\  VER="$1"
    \\  # The data directory that takes the place of the one the service has, or with `keep` after it only of
    \\  # none.
    \\  DATA_ASKED="${2:-}"
    \\  KEEP="${3:-}"
    \\  if [ -z "$VER" ]; then refuse missing_args "The release to install was not named, so nothing was changed. Run this again."; fi
    \\  # What an install cannot do without is asked for before it makes anything.
    \\  no_flock() {
    \\    refuse no_flock
    \\  }
    \\  # The one of busybox cannot wait for a while, and says so as if the lock were held.
    \\  case "$(flock --help 2>&1)" in *-w*) ;; *) no_flock ;; esac
    \\  if [ -z "$(show_service -p ActiveState)" ]; then
    \\    refuse no_systemd
    \\  fi
    \\  no_drop_in() {
    \\    see_drop_in 9>&-
++ "\n    NAMES=\"" ++ drop_in_detail ++ "\"\n" ++
    \\    if [ -n "$DROP_IN" ]; then refuse engine_unknown "The file $(printf '%s\n' "$DROP_IN" | one_line 1000)$NAMES"; fi
    \\  }
    \\  no_drop_in
    \\  LIB_EXISTED=0
    \\  if [ -d "$LIB" ]; then LIB_EXISTED=1; fi
    \\  # Stops as something could not be written in the programs' directory: WHY is what the program that
    \\  # tried says of it.
    \\  cannot_write() {
    \\    if [ "$LIB_EXISTED" -eq 0 ]; then rmdir "$LIB" 2>/dev/null || true; fi
    \\    case "$WHY" in *"No space left"*|*"uota exceeded"*) refuse disk_full ;; esac
    \\    stop "~/.local/lib/ravine could not be written on this server, so nothing was installed. Look there for what is at that place, and for whether this user may write there. Then run this again."
    \\  }
    \\  WHY=$(mkdir -p "$LIB" 2>&1) || cannot_write
    \\  # Leaves in DATA_ARG the data directory that the new unit names, nothing for the default one, and in
    \\  # DATA_DIR where it is. The computers of the one the service has are listed by an engine on it alone,
    \\  # so it stays unless another was asked for.
    \\  KEPT_DATA=no
    \\  choose_data() {
    \\    DATA_ARG="$DATA_ASKED"
    \\    if [ -z "$DATA_ASKED" ] || [ "$KEEP" = keep ]; then
    \\      see_served 9>&-
    \\      see_data "" 9>&-
    \\      KEPT_DATA="$KNOWN"
    \\      if [ "$KNOWN" = yes ]; then DATA_ARG="$OWN_DATA"; fi
    \\    fi
    \\    DATA_DIR="${DATA_ARG:-$HOME_CLEAN/.local/share/ravine}"
    \\  }
    \\  choose_data
    \\  look "$DATA_DIR"
    \\  # An install that was cut between its two renames left the version it was to replace under
    \\  # another name.
    \\  for left in "$LIB"/.old-*; do
    \\    if is_left "${left##*/}" .old- && [ -f "$left/ravine-engine" ] && [ ! -e "$LIB/$LEFT" ] && [ ! -L "$LIB/$LEFT" ]; then
    \\      WHY=$(mv "$left" "$LIB/$LEFT" 2>&1) || cannot_write
    \\    fi
    \\  done
    \\  clear_all_left() { for kind in .staging- .ready- .gone-; do clear_left "$kind"; done; }
    \\  clear_all_left
    \\  clear_kept gone
    \\  # A copy that an install was removing as it was cut, with its last file gone.
    \\  for left in "$LIB"/[0-9]*; do
    \\    case "${left##*/}" in *[!0-9A-Za-z._~-]*) continue ;; esac
    \\    if [ -d "$left" ] && [ ! -L "$left" ] && ! on_route "/${left##*/}"; then rmdir "$left" 2>/dev/null || true; fi
    \\  done
    \\  STAGE="$LIB/.staging-$VER-$$"
    \\  # An uninstall that ends now takes the programs' directory with it.
    \\  mkdir -m 0700 "$STAGE" 2>/dev/null || WHY=$(mkdir -p "$LIB" 2>&1 && mkdir -m 0700 "$STAGE" 2>&1) || cannot_write
    \\  # An uninstall takes the directory of an install that waits for its files.
    \\  TAKEN="an uninstall ran on this server meanwhile, so nothing was installed"
    \\  cleanup_stage() {
    \\    if [ ! -d "$STAGE" ]; then LIB_EXISTED=0; fi
    \\    rm -rf "$STAGE" "$LIB/.gone-$VER-$$"
    \\    if [ "$LIB_EXISTED" -eq 0 ]; then
    \\      rmdir "$LIB" 2>/dev/null || true
    \\    fi
    \\  }
    \\  check_bin_target() {
    \\    if [ -L "$BIN" ] && leads_in "$BIN"; then return; fi
    \\    # Looked at last: an uninstall may take the link while it is read.
    \\    if [ -e "$BIN" ] || [ -L "$BIN" ]; then refuse file_in_way; fi
    \\  }
    \\  check_bin_target
    \\  # The directory of a version is an install's to remove, and the link to it and the unit are
    \\  # replaced: no data may be in it, and none of them on the way to it.
    \\  check_data() {
    \\    look "$DATA_DIR"
    \\    if on_route "/$VER"; then
    \\      stop "the data directory is inside the directory of the programs, or reached through it, and an install replaces that"
    \\    fi
    \\    if passes "$BIN_REAL"; then stop "the way to the data directory goes through $BIN, which an install replaces"; fi
    \\    if passes "$UNIT_REAL"; then stop "the way to the data directory goes through $UNIT, which an install replaces"; fi
    \\  }
    \\  check_data
    \\  # An install that was cut is settled first, and the server judged by what it has then. While
    \\  # another one runs its mark is there too, and it has the lock.
    \\  if [ -d "$KEPT" ]; then
    \\    HELD=0
    \\    take_lock -n 2>/dev/null || HELD=$?
    \\    if [ "$HELD" -eq 0 ]; then
    \\      trap '' HUP PIPE
    \\      settle
    \\      trap - HUP PIPE
    \\    fi
    \\    exec 9>&-
    \\    # The service can be another one now, with a data directory of its own.
    \\    choose_data
    \\    check_data
    \\  fi
    \\  printf 'HOME=%s\nDATA=%s\n' "$HOME_CLEAN" "$DATA_DIR"
    \\  if [ "$KEPT_DATA" = yes ]; then printf 'RAVINE_OWN_DATA %s\n' "$DATA_ARG"; fi
    \\  see
    \\  WAS="$SERVED|$ITS_DATA"
    \\  WAS_FOUND="$FOUND"
    \\  WAS_ACTIVE="$ACTIVE"
    \\  # Whether this release is put there again when the server has it: the Mac says so with the hashes.
    \\  AGAIN=no
    \\  printf 'RAVINE_READY\n'
    \\  MANIFEST="$STAGE/.manifest"
    \\  # What the shell writes itself, it does not say why it cannot.
    \\  not_listed() {
    \\    if [ ! -d "$STAGE" ]; then stop "$TAKEN"; fi
    \\    WHY=$(head -c 65536 /dev/zero | tee "$STAGE/.room" 2>&1 >/dev/null)
    \\    cannot_write
    \\  }
    \\  if ! true 2>/dev/null >"$MANIFEST"; then not_listed; fi
    \\  GOT_END=0
    \\  while IFS=' ' read -r fname fhash; do
    \\    if [ "$fname" = "END" ]; then
    \\      GOT_END=1
    \\      break
    \\    fi
    \\    if [ "$fname" = "AGAIN" ]; then
    \\      AGAIN=yes
    \\      continue
    \\    fi
    \\    case "$fname" in
    \\      ravine|ravine-engine|ravine-helper|libkrun.so|gvproxy|vmlinux) ;;
    \\      *) refuse bad_manifest ;;
    \\    esac
    \\    if [ -z "$fhash" ]; then
    \\      refuse bad_manifest
    \\    fi
    \\    if ! printf '%s %s\n' "$fname" "$fhash" 2>/dev/null >>"$MANIFEST"; then not_listed; fi
    \\  done
    \\  if [ "$GOT_END" -ne 1 ]; then
    \\    refuse bad_manifest
    \\  fi
    \\  # Once it has the files, the install goes on to its end though nobody listens any more.
    \\  trap '' HUP PIPE
    \\  printf 'RAVINE_STREAM\n'
    \\  if [ ! -d "$STAGE" ]; then stop "$TAKEN"; fi
    \\  if ! WHY=$(tar -xf - -C "$STAGE" 2>&1); then
    \\    if [ ! -d "$STAGE" ]; then stop "$TAKEN"; fi
    \\    case "$WHY" in *"No space left"*|*"uota exceeded"*) refuse disk_full ;; esac
    \\    refuse tar_failed
    \\  fi
    \\  # It has them all. An uninstall takes the directory by a rename too: only one of the two is made.
    \\  READY="$LIB/.ready-$VER-$$"
    \\  if [ -e "$READY" ] || ! mv "$STAGE" "$READY" 2>/dev/null; then stop "$TAKEN"; fi
    \\  STAGE="$READY"
    \\  MANIFEST="$STAGE/.manifest"
    \\  step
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
    \\    step
    \\  done < "$MANIFEST"
    \\  rm -f "$MANIFEST"
    \\  chmod 0755 "$STAGE/ravine" "$STAGE/ravine-engine" "$STAGE/ravine-helper" "$STAGE/gvproxy" || { cleanup_stage; exit 1; }
    \\  chmod 0644 "$STAGE/libkrun.so" "$STAGE/vmlinux" || { cleanup_stage; exit 1; }
    \\  chmod 0755 "$STAGE" || { cleanup_stage; exit 1; }
    \\  # They are the release they are said to be, and run here.
    \\  SAYS=$(limited "$STAGE/ravine" --version 2>/dev/null | one_line 200)
    \\  case "$SAYS" in
    \\    "ravine $VER"|"ravine $VER,"*) ;;
    \\    "ravine "*)
    \\      SAYS=${SAYS#ravine }
    \\      refuse wrong_files "The files sent are those of Ravine ${SAYS%%,*}, not $VER. Nothing was installed."
    \\      ;;
    \\    *) refuse wrong_files "The ravine that was sent does not run on this server. Nothing was installed." ;;
    \\  esac
    \\  step
    \\  # One install at a time from here: one that nobody waits for any more may still be at it. The
    \\  # lock goes with this process.
    \\  HELD=0
    \\  take_lock -w 240 2>/dev/null || HELD=$?
    \\  case "$HELD" in
    \\    0) ;;
    \\    1) refuse busy ;;
    \\    *) no_flock ;;
    \\  esac
    \\  step
    \\  if [ -d "$KEPT" ]; then settle; fi
    \\  # The files took their time: what the Mac judged is there still, or nothing is installed. A
    \\  # service that tells no release and was stopped then may run now.
    \\  see
    \\  CHANGED=no
    \\  if [ "$SERVED|$ITS_DATA" != "$WAS" ] || [ "$FOUND" != "$WAS_FOUND" ] || { [ -z "$SERVED" ] && [ "$ACTIVE" = yes ] && [ "$WAS_ACTIVE" = no ]; }; then CHANGED=yes; fi
    \\  # This very release, put there meanwhile with the data directory asked for, is replaced as it is
    \\  # when it was there from the start.
    \\  if [ "$AGAIN" = yes ] && [ "$SERVED" = "$SAYS" ] && [ "$SAME_DATA" = yes ]; then
    \\    case "$FOUND" in "$WAS_FOUND"|"$SAYS") CHANGED=no ;; esac
    \\  fi
    \\  if [ "$CHANGED" = yes ]; then
    \\    # An uninstall may have left the programs' directory to this install alone.
    \\    LIB_EXISTED=0
    \\    refuse changed_meanwhile
    \\  fi
    \\  step
    \\  check_bin_target
    \\  check_data
    \\  no_drop_in
    \\  # Nothing in place is moved or written into: it may be what the service starts. The new files go
    \\  # beside it, under a name nothing has, and are used where they are when they are there already.
    \\  # What names a thing is written only once that thing is on the disk, whatever its power does.
    \\  same_files() {
    \\    for file in ravine ravine-engine ravine-helper libkrun.so gvproxy vmlinux; do
    \\      if [ ! -f "$1/$file" ] || [ -L "$1/$file" ] || ! cmp -s "$STAGE/$file" "$1/$file"; then return 1; fi
    \\    done
    \\    [ -x "$1/ravine" ] && [ -x "$1/ravine-engine" ] && [ -x "$1/ravine-helper" ] && [ -x "$1/gvproxy" ]
    \\  }
    \\  NAME="$VER"
    \\  COPIES=1
    \\  while on_route "/$NAME" || [ -e "$LIB/$NAME" ] || [ -L "$LIB/$NAME" ]; do
    \\    if ! on_route "/$NAME" && [ -d "$LIB/$NAME" ] && [ ! -L "$LIB/$NAME" ] && same_files "$LIB/$NAME"; then break; fi
    \\    COPIES=$((COPIES + 1))
    \\    # No version has a `~`.
    \\    NAME="$VER~$COPIES"
    \\  done
    \\  DEST="$LIB/$NAME"
    \\  if [ -d "$DEST" ]; then
    \\    # An install of an older Ravine flushed nothing.
    \\    flush "$DEST"/* "$DEST"
    \\    cleanup_stage
    \\  else
    \\    flush "$STAGE"/* "$STAGE"
    \\    mv "$STAGE" "$DEST" || stop "the files could not be put in place"
    \\  fi
    \\  flush "$LIB"
    \\  # Removes the copies of this version that hold an install's files alone, but for those named $@,
    \\  # what the way to the data goes through, and what a process was started with: the helper of a
    \\  # running computer names its `gvproxy` there.
    \\  clear_copies() {
    \\    if [ -r /proc/self/cmdline ]; then
    \\      RUNNING=$(cat /proc/[0-9]*/cmdline 2>/dev/null | tr '\0' ' ' | tr -s /)
    \\    else
    \\      RUNNING=$(ps -A -o args= 2>/dev/null | tr -s /)
    \\    fi
    \\    if [ -z "$RUNNING" ]; then return; fi
    \\    for left in "$LIB/$VER" "$LIB/$VER~"*; do
    \\      copy=${left##*/}
    \\      case " $* " in *" $copy "*) continue ;; esac
    \\      case "$RUNNING" in *"$LIB/$copy/"*|*"$LIB_REAL/$copy/"*) continue ;; esac
    \\      if [ ! -f "$left/ravine-engine" ] || [ -L "$left" ] || on_route "/$copy" || ! only_files "$left"; then continue; fi
    \\      take_files "$left" || true
    \\    done
    \\  }
    \\  # Of a version that does not start, only the copy that ran last stays beside it. The one just
    \\  # replaced is that one when its engine answered, or when there is no other.
    \\  keep_last() {
    \\    if [ "$ANSWERS" = no ]; then
    \\      OTHERS=""
    \\      for left in "$LIB/$VER" "$LIB/$VER~"*; do
    \\        case "${left##*/}" in "$NAME"|"$BEFORE") continue ;; esac
    \\        if [ -f "$left/ravine-engine" ]; then OTHERS="$OTHERS ${left##*/}"; fi
    \\      done
    \\      BEFORE=${OTHERS:-$BEFORE}
    \\    fi
    \\    clear_copies "$NAME" "$BEFORE"
    \\  }
    \\  step
    \\  # Another engine is looked at below.
    \\  BEFORE=${SERVED_PATH%/ravine}
    \\  BEFORE=${BEFORE##*/}
    \\  CANNOT="the service or the link to it could not be written, so what the server ran before was left there"
    \\  cannot() {
    \\    clear_kept
    \\    # Its files are of no use to anybody, and the disk may be full.
    \\    clear_copies "$BEFORE"
    \\    stop "$CANNOT"
    \\  }
    \\  FIRST_ONE=no
    \\  if [ ! -e "$UNIT" ] && [ ! -L "$UNIT" ]; then
    \\    FIRST_ONE=yes
    \\    CANNOT="the service or the link to it could not be written, so nothing was installed"
    \\  fi
    \\  mkdir -p "$HOME_CLEAN/.local/bin" "$UNIT_DIR" || cannot
    \\  # The mark, whole before it has its name.
    \\  clear_kept
    \\  MARK="$KEPT.$$"
    \\  mkdir -m 0700 "$MARK" || cannot
    \\  if [ -n "$DATA_ARG" ]; then
    \\    EXEC_LINE="ExecStart=%h/.local/lib/ravine/$NAME/ravine-engine --driver helper --systemd-scope --data $DATA_ARG --helper %h/.local/lib/ravine/$NAME/ravine-helper --libkrun %h/.local/lib/ravine/$NAME/libkrun.so --gvproxy %h/.local/lib/ravine/$NAME/gvproxy --kernel %h/.local/lib/ravine/$NAME/vmlinux --base-disk $DATA_ARG/base/disk.raw"
    \\  else
    \\    EXEC_LINE="ExecStart=%h/.local/lib/ravine/$NAME/ravine-engine --driver helper --systemd-scope --helper %h/.local/lib/ravine/$NAME/ravine-helper --libkrun %h/.local/lib/ravine/$NAME/libkrun.so --gvproxy %h/.local/lib/ravine/$NAME/gvproxy --kernel %h/.local/lib/ravine/$NAME/vmlinux --base-disk %h/.local/share/ravine/base/disk.raw"
    \\  fi
    \\  printf '[Unit]\nDescription=Ravine engine\n\n[Service]\nType=exec\n%s\nKillMode=process\nTimeoutStopSec=90\nRestart=on-failure\nRestartSec=5\nUMask=0077\nLimitCORE=0\nNoNewPrivileges=yes\n\n[Install]\nWantedBy=default.target\n' "$EXEC_LINE" > "$MARK/tried" && chmod 0644 "$MARK/tried" && ln -s "$DEST/ravine" "$MARK/tried-link" || cannot
    \\  if [ -d "$KEPT" ]; then
    \\    # Of an install whose engine does not answer, or of a first one that never ran: this one takes its
    \\    # place, and goes back to what that one was to replace. This has its place back first, so that the
    \\    # unit there is always one of the two of the mark.
    \\    if has_before; then place_before || cannot; fi
    \\    rm -f "$KEPT/started"
    \\    for file in tried-link tried; do
    \\      if [ ! -L "$MARK/$file" ]; then flush "$MARK/$file"; fi
    \\      mv -f "$MARK/$file" "$KEPT/$file" || cannot
    \\    done
    \\    flush "$KEPT"
    \\  else
    \\    if { [ -e "$UNIT" ] || [ -L "$UNIT" ]; } && ! copy "$UNIT" "$MARK/unit"; then cannot; fi
    \\    if [ -L "$BIN" ] && ! copy "$BIN" "$MARK/link"; then cannot; fi
    \\    if [ "$FIRST_ONE" = yes ] && [ -n "$(show_service -p FragmentPath --value 9>&-)" ] && ! true 2>/dev/null >"$MARK/elsewhere"; then cannot; fi
    \\    for file in tried unit elsewhere; do
    \\      if [ -f "$MARK/$file" ]; then flush "$MARK/$file"; fi
    \\    done
    \\    flush "$MARK"
    \\    mv "$MARK" "$KEPT" || cannot
    \\  fi
    \\  clear_kept
    \\  flush "$HOME_CLEAN/.local/lib"
    \\  say 'RAVINE_PHASE service'
    \\  # The step that systemd did not do.
    \\  REFUSED=""
    \\  if ! place tried tried-link; then
    \\    if [ "$FIRST_ONE" = yes ]; then
    \\      rm -f "$UNIT"
    \\      drop_kept
    \\      cannot
    \\    fi
    \\    go_back look
    \\    if [ "$WENT" = back ]; then cannot; fi
    \\    CAME=ended
    \\  else
    \\    start_engine restart must
    \\    CAME="$STATE"
    \\    case "$CAME" in
    \\      answers)
    \\        drop_kept
    \\        # The new version runs: the copies it replaced go, and what older installs kept of one.
    \\        clear_copies "$NAME"
    \\        clear_left .old-
    \\        printf 'HOME=%s\nDATA=%s\nRAVINE_OK\n' "$HOME_CLEAN" "$DATA_DIR"
    \\        exit 0
    \\        ;;
    \\      slow) still_starting "$VER" ;;
    \\      ended) go_back restart ;;
    \\      refused)
    \\        REFUSED="$STEP"
    \\        # What ran before runs on where nothing was restarted. An engine that may have been started may
    \\        # have answered, and written its data: its unit stays, and the next install settles it. What a
    \\        # first install put there stays for the next one too.
    \\        WENT=cut
    \\        if [ "$MAY_RUN" = no ]; then go_back look; fi
    \\        ;;
    \\    esac
    \\  fi
    \\  if [ "$CAME" = ended ]; then
    \\    say RAVINE_SERVICE_FAILED
    \\    if [ "$STATE" = refused ]; then REFUSED="$STEP"; fi
    \\  fi
    \\  if [ "$WENT" = back ]; then
    \\    named_by "$UNIT"
    \\    clear_copies "$NAMED"
    \\  fi
    \\  if [ -n "$REFUSED" ]; then systemd_failed "$REFUSED" "$VER"; fi
    \\  if [ "$WENT" = back ]; then
    \\    still_runs
    \\    refuse went_back "Ravine $VER did not start on this server, so ${RUNS:-what ran before} runs there again."
    \\  fi
    \\  if [ "$WENT" = none ]; then
    \\    drop_kept
    \\    keep_last
    \\  fi
    \\  refuse none_runs "Ravine $VER did not start on this server, and no other release runs there now. The computers and their data are kept."
    \\}
    \\
;

pub const uninstall_script: []const u8 = script_head ++
    \\  DATA_ARG="${1:-}"
    \\  if [ -n "$DATA_ARG" ]; then
    \\    DATA_DIR="$DATA_ARG"
    \\  else
    \\    DATA_DIR="$HOME_CLEAN/.local/share/ravine"
    \\  fi
    \\  look "$DATA_DIR"
    \\  REMOVED_SERVICE=0
    \\  REMOVED_BIN=0
    \\  REMOVED_LIB=0
    \\  # An install that has all its files would put everything back, nobody connected or not: it has the
    \\  # lock from the moment they go in place, and a directory .ready- until then. None passes this one
    \\  # while it runs. One that still waits for its files may wait for hours after its connection was
    \\  # lost: its directory is taken, and it ends once it goes on. WAITING are those there now, not one
    \\  # that comes later.
    \\  WAITING=""
    \\  UNDER_WAY="An install is still finishing on this server, so nothing was removed. Try again in a few minutes."
    \\  NO_FLOCK="The program flock, of the package util-linux, is missing on this server or does not work, and only it tells whether an engine still uses the data. Nothing was removed. Install it, then run this again."
    \\  # Without that directory nothing is installed, and there is nowhere for the lock: an install that
    \\  # comes meanwhile makes it. It is looked for before the engine is stopped, and before each thing
    \\  # is removed.
    \\  alone() { if [ "$LOCKED" -eq 0 ] && [ -d "$HOME_CLEAN/.local/lib" ]; then refuse busy "$UNDER_WAY"; fi; }
    \\  LOCKED=0
    \\  if [ -d "$HOME_CLEAN/.local/lib" ]; then
    \\    LOCKED=1
    \\    HELD=0
    \\    take_lock -n 2>/dev/null || HELD=$?
    \\    case "$HELD" in 0) ;; 1) refuse busy "$UNDER_WAY" ;; *) refuse no_flock "$NO_FLOCK" ;; esac
    \\    for left in "$LIB"/.staging-*; do
    \\      if is_under_way "${left##*/}" .staging-; then WAITING="$WAITING ${left##*/}"; fi
    \\    done
    \\    for left in "$LIB"/.ready-*; do
    \\      if is_under_way "${left##*/}" .ready-; then refuse busy "$UNDER_WAY"; fi
    \\    done
    \\  fi
    \\  # An engine holds a lock on its data directory for as long as it runs, whoever started it. Leaves
    \\  # 1 in HELD when one does. Stops when it cannot be told.
    \\  ask_data() {
    \\    HELD=0
    \\    if [ ! -d "$DATA_DIR" ]; then return; fi
    \\    if [ ! -r "$DATA_DIR" ]; then
    \\      stop "whether an engine runs with the data in $DATA_DIR could not be told, as this user cannot open it, so nothing was removed"
    \\    fi
    \\    flock -n -s "$DATA_DIR" true 2>/dev/null || HELD=$?
    \\    if [ "$HELD" -gt 1 ]; then refuse no_flock "$NO_FLOCK"; fi
    \\  }
    \\  # Looks among the processes for an engine of this user started from the programs' directory, and
    \\  # leaves its number in ENGINE, or nothing. Fails when they cannot all be seen. An engine keeps
    \\  # what it runs from its own user (`/proc/<pid>/exe`): the command line tells, unless it is no
    \\  # whole path. One of those is left in MAYBE: it may be another install's.
    \\  find_engine() {
    \\    ENGINE=""
    \\    MAYBE=""
    \\    # A system may show a user no process but their own, and then not this one of theirs.
    \\    IFS= read -r NAME 2>/dev/null </proc/1/comm || return 1
    \\    ME=$(id -u) || return 1
    \\    for proc in /proc/[0-9]*; do
    \\      NAME=""
    \\      IFS= read -r NAME 2>/dev/null <"$proc/comm" || true
    \\      if [ "$NAME" != ravine-engine ]; then continue; fi
    \\      OWNER=""
    \\      STATE=""
    \\      while read -r KEY ID REST; do
    \\        case "$KEY" in Uid:) OWNER="$ID" ;; State:) STATE="$ID" ;; esac
    \\      done 2>/dev/null <"$proc/status" || true
    \\      # One that ended and was not collected yet runs no more.
    \\      if [ "$OWNER" != "$ME" ] || [ "$STATE" = Z ] || [ "$STATE" = X ]; then continue; fi
    \\      RUNS=$(tr '\0' '\n' 2>/dev/null <"$proc/cmdline" | head -n 1)
    \\      case "$RUNS" in
    \\        /*)
    \\          WAY="$ROUTE"
    \\          follow "$RUNS"
    \\          ROUTE="$WAY"
    \\          case "$AT/" in "$LIB_REAL/"*) ENGINE=${proc#/proc/}; return 0 ;; esac
    \\          ;;
    \\        *) MAYBE=${proc#/proc/} ;;
    \\      esac
    \\    done
    \\  }
    \\  # Asked before the engine is stopped too: what cannot be told then stops nothing.
    \\  ask_data
    \\  # The files go only once the engine is known to be stopped.
    \\  if command -v systemctl >/dev/null 2>&1; then
    \\    alone
    \\    # A service whose unit has no file any more cannot be disabled, and can be stopped.
    \\    service disable --now ravine-engine.service >/dev/null 2>&1 ||
    \\      service stop ravine-engine.service >/dev/null 2>&1 || true
    \\    SHOWN=$(service show -p LoadState -p ActiveState ravine-engine.service 2>/dev/null) || SHOWN=""
    \\    case "$NL$SHOWN$NL" in
    \\      *"${NL}ActiveState=inactive$NL"*|*"${NL}ActiveState=failed$NL"*) ;;
    \\      *"${NL}ActiveState="*) stop "the engine is still running, so nothing was removed" ;;
    \\      *)
    \\        # With no answer, the engine is stopped when no process is one.
    \\        find_engine || stop "whether the engine is stopped could not be told, as systemctl --user did not answer and the processes of this server could not be looked at, so nothing was removed. Sign in to the server as this user so that systemctl --user status answers, then run this again."
    \\        if [ -n "$ENGINE" ]; then stop "the engine is still running as process $ENGINE, and systemctl --user did not answer to stop it, so nothing was removed. On the server, run kill $ENGINE, then run this again."; fi
    \\        if [ -n "$MAYBE" ]; then stop "systemctl --user did not answer, and a ravine-engine runs as process $MAYBE; if it is this install's, stop it with kill $MAYBE. Nothing was removed. Run this again once it has ended."; fi
    \\        ;;
    \\    esac
    \\  fi
    \\  ask_data
    \\  if [ "$HELD" -ne 0 ]; then stop "an engine is still running with the data in $DATA_DIR, so nothing was removed"; fi
    \\  if { [ -e "$UNIT" ] || [ -L "$UNIT" ]; } && ! passes "$UNIT_REAL"; then
    \\    alone
    \\    rm -f "$UNIT" || stop "$UNIT could not be removed"
    \\    REMOVED_SERVICE=1
    \\  fi
    \\  # With the unit goes the mark of an install that was cut: there is none to end any more.
    \\  if [ "$LOCKED" -eq 1 ]; then drop_kept; fi
    \\  if command -v systemctl >/dev/null 2>&1; then
    \\    service daemon-reload >/dev/null 2>&1 || true
    \\  fi
    \\  if [ -L "$BIN" ] && leads_in "$BIN" && ! passes "$BIN_REAL"; then
    \\    alone
    \\    rm -f "$BIN" || stop "$BIN could not be removed"
    \\    REMOVED_BIN=1
    \\  fi
    \\  alone
    \\  if [ -d "$LIB" ] && [ ! -L "$LIB" ] && [ "$LOCKED" -eq 1 ]; then
    \\    for name in $WAITING; do
    \\      if on_route "/$name"; then continue; fi
    \\      GONE="$LIB/.gone-${name#.staging-}"
    \\      # One that has its files by now waits for the lock, and is whole once this ends.
    \\      if [ -e "$GONE" ] || ! mv "$LIB/$name" "$GONE" 2>/dev/null; then continue; fi
    \\      take_files "$GONE" || true
    \\      REMOVED_LIB=1
    \\    done
    \\    for kind in .staging- .ready- .gone- .old-; do clear_left "$kind"; done
    \\    for entry in "$LIB"/*; do
    \\      if [ ! -d "$entry" ] || [ -L "$entry" ]; then continue; fi
    \\      if on_route "/${entry##*/}"; then continue; fi
    \\      if [ ! -f "$entry/ravine-engine" ]; then
    \\        # An uninstall that was cut may have left a version's directory empty.
    \\        case "${entry##*/}" in [0-9]*) if rmdir "$entry" 2>/dev/null; then REMOVED_LIB=1; fi ;; esac
    \\        continue
    \\      fi
    \\      take_files "$entry" || stop "$entry could not be removed"
    \\      REMOVED_LIB=1
    \\    done
    \\    if ! on_route "" && rmdir "$LIB" 2>/dev/null; then REMOVED_LIB=1; fi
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
    var words: [script_words_max][]const u8 = undefined;
    const ran = try remote.runBounded(gpa, ssh_z, opts.ssh_target, scriptCommand(&words, null, opts.remote_data_dir, false), .{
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

const script_words_max = 6;

/// The command that runs a script given on its standard input with the arguments given.
fn scriptCommand(buf: *[script_words_max][]const u8, version: ?[]const u8, data_dir: ?[]const u8, keeps_data: bool) []const []const u8 {
    buf[0..3].* = .{ "sh", "-s", "--" };
    var n: usize = 3;
    for ([_]?[]const u8{ version, data_dir, if (keeps_data and data_dir != null) "keep" else null }) |given| {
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
    served_path: []const u8 = "",
    served_version: []const u8 = "",
    same_data: []const u8 = "",
    own_data: []const u8 = "",
    drop_in: []const u8 = "",
    service_active: []const u8 = "",
    lib_exists: []const u8 = "",
    cut: []const u8 = "",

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

const kvm_missing_detail = "/dev/kvm not found: this server cannot run computers until virtualization is turned on for it";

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
    const mine: Release = .{ .version = opts.local_version, .protocol = opts.local_protocol, .min_protocol = opts.min_protocol };
    const seen: Seen = .of(res.service_active, said.served_version, said.ravine_version);
    const judged = judge(seen, mine);
    if (seen.shown(judged)) |v| {
        res.installed_version = try gpa.dupe(u8, v.version);
        res.installed_protocol = v.protocol;
    }
    // The first `ravine` in the path can be another than the one of the engine that runs.
    const of_served = seen.served != null and !seen.showsFound(judged);
    const ravine_path = if (of_served or said.ravine_path.len == 0) said.served_path else said.ravine_path;
    if (ravine_path.len > 0) res.installed_ravine_path = try gpa.dupe(u8, ravine_path);
    // It compares the service's directory with the one asked for: with none asked for, it says nothing.
    res.serves_data_dir = opts.remote_data_dir == null or !is(u8, said.same_data, "no");
    var data_unusable = false;
    if (opts.remote_data_dir == null and said.own_data.len > 0) {
        data_unusable = !hosts.validRemoteData(said.own_data);
        res.serves_data_dir = !data_unusable;
        if (!data_unusable) res.kept_data_dir = try gpa.dupe(u8, said.own_data);
    } else if (!res.serves_data_dir) {
        res.left_data_dir = if (said.own_data.len > 0)
            try gpa.dupe(u8, said.own_data)
        else
            try std.fmt.allocPrint(gpa, "{s}/.local/share/ravine", .{std.mem.trimEnd(u8, said.home, "/")});
    }
    res.tells_running_engine = res.platform != .linux or seen.served != null;
    res.relation = judged.relation();
    res.engine_unknown = judged == .hidden;

    const kvm, const cow, const linger = switch (res.platform) {
        .linux => linux: {
            res.kvm_ok = is(u8, said.kvm_state, "ok");
            res.cow_ok = is(u8, said.cow_state, "ok");
            res.linger_ok = is(u8, said.linger_state, "on");
            break :linux .{
                if (res.kvm_ok) "kvm group" else if (is(u8, said.kvm_state, "missing")) kvm_missing_detail else "/dev/kvm permission denied",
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

    res.outcome = checkOutcome(res, if (judged != .hidden) judged.relation() else if (seen.found) |v| v.relationTo(mine) else null);
    res.cut_install = is(u8, said.cut, "yes");
    if (said.drop_in.len > 0) {
        res.refusal = try std.fmt.allocPrint(gpa, "The file {s}{s}", .{ said.drop_in, drop_in_detail });
    } else if (res.engine_unknown and !res.cut_install) {
        res.refusal = try unknownDetail(gpa, res.service_active, opts.local_version);
    } else if (data_unusable and !res.cut_install) {
        res.refusal = try std.fmt.allocPrint(gpa, data_unusable_detail, .{said.own_data});
    }
    if (res.cut_install and (res.outcome == .installed or res.outcome == .newer_installed)) res.outcome = .older_installed;
    // Turning virtualization on is done where the server is set up, by no command run on it.
    if (res.outcome == .root_needed and !is(u8, said.kvm_state, "missing")) {
        res.root_command = try buildRootCommand(gpa, opts.ssh_target, opts.remote_data_dir orelse res.kept_data_dir, !res.kvm_ok, !res.linger_ok, !res.cow_ok);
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

/// How a release stands to this machine's.
pub const VersionRelation = enum { older, same, newer };

/// The release this machine would install, and the wire protocols it speaks.
const Release = struct { version: []const u8, protocol: u16, min_protocol: u16 };

/// What a script saw of the releases a server has.
const Seen = struct {
    /// Whether `ravine-engine.service` runs.
    active: bool,
    /// The release of the engine that service starts; null when it does not tell it.
    served: ?ParsedVersion,
    /// Its `ravine` says something of itself, and no release that can be read.
    unread: bool = false,
    /// The release of the first `ravine` in the path.
    found: ?ParsedVersion,

    /// Reads what the service's own `ravine` and the first in the path say of themselves.
    fn of(active: bool, served: []const u8, found: []const u8) Seen {
        const read = parseServed(served);
        return .{ .active = active, .served = read, .unread = read == null and served.len > 0, .found = parseVersionLine(found) };
    }

    /// The release a server judged so is told to have.
    fn shown(self: Seen, judged: Judged) ?ParsedVersion {
        return if (self.showsFound(judged)) self.found else self.served;
    }

    /// Whether that is the one in the path: of a newer server, the newer of its two.
    fn showsFound(self: Seen, judged: Judged) bool {
        const served = self.served orelse return true;
        const found = self.found orelse return false;
        return judged == .newer and compareSemver(found.version, served.version) == .gt;
    }
};

/// What may be done to a server: a `newer` one is never set back, and over a `hidden` one, whose
/// engine is of a release that cannot be read, nothing is installed. A service that is stopped and
/// says nothing at all of its release hides none: an install that failed can leave one.
const Judged = enum {
    none,
    older,
    same,
    newer,
    hidden,

    fn relation(self: Judged) ?VersionRelation {
        return switch (self) {
            .none, .hidden => null,
            .older => .older,
            .same => .same,
            .newer => .newer,
        };
    }
};

/// The one judge of a server's release, for its check and for an install. The release is that of the
/// engine the service starts: the first `ravine` in the path can be another. The server is newer as
/// soon as one of the two is, as an install replaces both.
fn judge(seen: Seen, mine: Release) Judged {
    const found = if (seen.found) |v| v.relationTo(mine) else null;
    if (found == .newer) return .newer;
    const relation = if (seen.served) |v| v.relationTo(mine) else if (seen.active or seen.unread) return .hidden else found orelse return .none;
    return switch (relation) {
        .older => .older,
        .same => .same,
        .newer => .newer,
    };
}

/// The release in the line a service's own `ravine` says of itself: `ravine 0.2.0, protocol 9`.
fn parseServed(line: []const u8) ?ParsedVersion {
    if (!std.mem.startsWith(u8, line, "ravine ")) return null;
    const parsed = parseVersionLine(line) orelse return null;
    return if (parseSemver(parsed.version) != null) parsed else null;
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
    var words: [script_words_max][]const u8 = undefined;
    const session = remote.spawn(ssh_z, opts.ssh_target, scriptCommand(&words, opts.version, opts.remote_data_dir, opts.keeps_data), opts.connect_timeout_s) catch |err| switch (err) {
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
    const ended: ?remote.Ended = if (push.reader.timed_out) null else remote.waitUntil(session.pid, push.deadline);
    if (ended == null) {
        push.reader.timed_out = true;
        remote.reap(session.pid);
    }
    return push.result(ended orelse .signalled);
}

/// An install under way: what `install_script` is sent, and what it said.
const Push = struct {
    gpa: std.mem.Allocator,
    opts: *const InstallOptions,
    bundle: *const Bundle,
    fd: sys.Fd,
    /// When the step under way is waited for no longer.
    deadline: socket.Deadline = .{ .end_ns = 0 },
    reader: LineReader = .{},
    /// The server waits for the files.
    ready: bool = false,
    /// The files are being sent: each part the server takes renews the time it has.
    sending: bool = false,
    /// The session took no more: nothing else is sent, and what it says is still read.
    send_failed: bool = false,
    /// The server has all the files.
    sent_all: bool = false,
    said_ok: bool = false,
    steps_left: usize = steps_max,
    said_service_failed: bool = false,
    /// How many times the script said what it saw of the releases there.
    looks: usize = 0,
    /// What ran before is being put back, or an install that was cut is settled, which can come to that.
    putting_back: bool = false,
    /// The server runs this release already, by an engine that answers: nothing was installed.
    there: bool = false,
    reason: ?Reason = null,
    mismatch: ?[]u8 = null,
    home: ?[]u8 = null,
    data: ?[]u8 = null,
    /// The data directory of the service, which this install keeps: empty for the default one.
    own_data: ?[]u8 = null,
    detail: ?[]u8 = null,
    /// What the script saw last of the releases there, and where the `ravine` of the engine is that the
    /// service starts.
    seen: ?[]u8 = null,
    at: ?[]u8 = null,

    fn deinit(self: *Push) void {
        for ([_]?[]u8{ self.mismatch, self.home, self.data, self.own_data, self.detail, self.seen, self.at }) |text| {
            if (text) |s| self.gpa.free(s);
        }
    }

    /// The script, then the hashes once it is ready for them, then the files once it has them all,
    /// then what it says to its end.
    fn run(self: *Push) InstallError!void {
        sys.setNonBlocking(self.fd) catch |err| switch (err) {
            // A send could then wait for ever.
            error.NonBlockingFailed => self.send_failed = true,
        };
        const limits = self.opts.limits;
        self.within(limits.ready_ms orelse (@as(u32, self.opts.connect_timeout_s) + 20) * 1000);
        self.send(install_script);
        self.ready = try self.reaches("RAVINE_READY");
        if (self.ready) {
            if (try self.settledBySight()) {
                // The script ends as nothing comes, and what it says of that is of no use.
                _ = c.shutdown(self.fd, c.SHUT.WR);
                return self.within(@min(limits.finish_ms, end_ms));
            }
            self.within(limits.stall_ms);
            try self.sendManifest();
            if (try self.reaches("RAVINE_STREAM")) {
                self.sending = true;
                try self.sendArchive();
                self.sent_all = !self.send_failed;
            }
        }
        _ = c.shutdown(self.fd, c.SHUT.WR);
        if (self.reader.timed_out) return;
        self.within(limits.finish_ms);
        while (self.reader.nextLine(self.fd, self.deadline)) |line| {
            self.renew(line);
            try self.take(line);
            // Its last word: only the session's own end is left, and nothing hangs on that.
            if (self.said_ok) return self.within(@min(limits.finish_ms, end_ms));
        }
    }

    /// Judges what the script saw. True when that ends the install: the server has a release that is
    /// not replaced, or runs this one already, with the data directory asked for, or keeps one that
    /// cannot be used.
    fn settledBySight(self: *Push) error{OutOfMemory}!bool {
        const seen = self.lastSeen() orelse return false;
        switch (judge(seen.releases, self.mine())) {
            .newer => {
                const found = seen.releases.shown(.newer).?.version;
                self.refuse(.newer_installed, try std.fmt.allocPrint(self.gpa, "the server runs a newer Ravine ({s}) than this machine ({s}): update Ravine on this Mac. Servers are never downgraded.", .{ found, self.opts.version }));
            },
            .hidden => self.refuse(.engine_unknown, try unknownDetail(self.gpa, seen.releases.active, self.opts.version)),
            .none, .older, .same => |judged| {
                if (self.own_data) |dir| if (dir.len > 0 and !hosts.validRemoteData(dir)) {
                    self.refuse(.engine_unknown, try std.fmt.allocPrint(self.gpa, data_unusable_detail, .{dir}));
                    return true;
                };
                if (judged != .same) return false;
                if (self.opts.replace_same or !seen.settled or !seen.answers or !seen.asked_data) return false;
                self.there = true;
            },
        }
        return true;
    }

    /// Why nothing is installed, and the sentence that says it, which this takes over: one is never set
    /// without the other, or the words of one reason would be said for another. Without a sentence it is
    /// `Reason.sentence`.
    fn refuse(self: *Push, reason: Reason, detail: ?[]u8) void {
        if (self.detail) |old| self.gpa.free(old);
        self.reason = reason;
        self.detail = detail;
    }

    fn mine(self: *const Push) Release {
        return .{ .version = self.opts.version, .protocol = self.opts.local_protocol, .min_protocol = self.opts.min_protocol };
    }

    /// The last line `RAVINE_SEEN <service runs>|<no install was cut>|<its engine answers>|<it has the
    /// data directory asked for>|<its release>|<the path's>`.
    fn lastSeen(self: *const Push) ?struct { releases: Seen, settled: bool, answers: bool, asked_data: bool } {
        var parts = std.mem.splitScalar(u8, self.seen orelse return null, '|');
        const active = parts.first();
        const settled = parts.next() orelse return null;
        const answers = parts.next() orelse return null;
        const asked_data = parts.next() orelse return null;
        const served = parts.next() orelse return null;
        const found = parts.next() orelse return null;
        return .{
            .releases = .of(std.mem.eql(u8, active, "yes"), served, found),
            .settled = std.mem.eql(u8, settled, "yes"),
            .answers = std.mem.eql(u8, answers, "yes"),
            .asked_data = std.mem.eql(u8, asked_data, "yes"),
        };
    }

    /// How long the session of an install that is done is waited for.
    const end_ms = 2000;

    /// The most steps that renew the wait for the end. `install_script` says fewer: five for each of
    /// the six starts of a service it can come to, when an install that was cut is settled twice and
    /// this one then goes back, and some fifteen of its own.
    const steps_max = 60;

    /// A step the script says it took renews the wait for the next.
    fn renew(self: *Push, line: []const u8) void {
        const step = std.mem.eql(u8, line, "RAVINE_STEP") or std.mem.startsWith(u8, line, "RAVINE_PHASE ");
        if (!step or self.steps_left == 0) return;
        self.steps_left -= 1;
        self.within(self.opts.limits.finish_ms);
    }

    /// The step that starts now is waited for `ms`. A clock that cannot be read ends every wait.
    fn within(self: *Push, ms: u32) void {
        self.deadline = socket.Deadline.afterMs(ms) catch .{ .end_ns = 0 };
    }

    /// Sends the whole of `bytes`, or until the deadline of the step.
    fn send(self: *Push, bytes: []const u8) void {
        var left = bytes;
        while (left.len > 0 and !self.send_failed) {
            const sent = socket.sendSome(self.fd, left) catch |err| switch (err) {
                error.SendFailed => {
                    self.send_failed = true;
                    return;
                },
            };
            left = left[sent..];
            if (sent > 0 and self.sending) self.within(self.opts.limits.stall_ms);
            if (sent == 0 and !waitFor(self.fd, socket.poll_out, self.deadline)) {
                self.reader.timed_out = true;
                self.send_failed = true;
            }
        }
    }

    fn report(self: *const Push, phase: InstallPhase, sent: u64, total: u64) void {
        if (self.opts.progress_fn) |progress| progress(self.opts.progress_ctx, phase, sent, total);
    }

    /// Reads up to the line `marker`: false when the script says an error, or ends, before it.
    fn reaches(self: *Push, marker: []const u8) InstallError!bool {
        if (self.send_failed) return false;
        while (self.reader.nextLine(self.fd, self.deadline)) |line| {
            if (std.mem.eql(u8, line, marker)) return true;
            // An install that was cut is settled before this one is ready.
            self.renew(line);
            try self.take(line);
            if (std.mem.startsWith(u8, line, error_prefix)) return false;
        }
        return false;
    }

    const error_prefix = "RAVINE_ERR ";

    /// Keeps what a line of the script says.
    fn take(self: *Push, line: []const u8) error{OutOfMemory}!void {
        if (std.mem.eql(u8, line, "RAVINE_PHASE service")) return self.report(.service, 0, 1);
        if (std.mem.eql(u8, line, "RAVINE_SERVICE_FAILED")) self.said_service_failed = true;
        if (std.mem.eql(u8, line, "RAVINE_OK")) self.said_ok = true;
        // The script takes no step before it is ready but to settle an install that was cut.
        if (std.mem.eql(u8, line, "RAVINE_BACK") or (!self.ready and std.mem.eql(u8, line, "RAVINE_STEP"))) self.putting_back = true;
        if (std.mem.startsWith(u8, line, "RAVINE_SEEN ")) {
            self.looks += 1;
            self.putting_back = false;
        }
        const why_prefix = "RAVINE_WHY ";
        if (std.mem.startsWith(u8, line, why_prefix)) {
            if (std.meta.stringToEnum(Reason, line[why_prefix.len..])) |reason| switch (reason) {
                // It is what a second look found, after the one this machine judged.
                .changed_meanwhile => if (self.looks > 1) self.refuse(reason, null),
                .engine_unknown, .busy, .no_flock, .no_systemd, .wrong_files, .file_in_way, .disk_full, .tar_failed, .bad_manifest, .missing_args, .went_back, .none_runs, .systemd_failed, .still_starting => self.refuse(reason, null),
                // This machine finds these, and not the script.
                .newer_installed, .unfinished, .putting_back => {},
            };
        }
        const mismatch_prefix = "RAVINE_HASH_MISMATCH ";
        for ([_]struct { []const u8, *?[]u8 }{
            .{ mismatch_prefix, &self.mismatch },
            .{ "HOME=", &self.home },
            .{ "DATA=", &self.data },
            .{ "RAVINE_OWN_DATA ", &self.own_data },
            .{ error_prefix, &self.detail },
            .{ "RAVINE_SEEN ", &self.seen },
            .{ "RAVINE_AT ", &self.at },
        }) |named| {
            const prefix, const slot = named;
            if (!std.mem.startsWith(u8, line, prefix)) continue;
            const text = line[prefix.len..];
            try replaceDupe(self.gpa, slot, if (slot == &self.mismatch) std.mem.trim(u8, text, " \t") else text);
        }
    }

    /// The name and the SHA-256 of each file, one a line, `AGAIN` when this release is put there again
    /// where the server has it, then `END`.
    fn sendManifest(self: *Push) InstallError!void {
        var buf: [1024]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        for (payload_files, self.bundle.files) |payload, file| {
            w.print("{s} {s}\n", .{ payload.name, file.sha256_hex }) catch return error.InvalidBundle;
        }
        w.writeAll(if (self.opts.replace_same) "AGAIN\nEND\n" else "END\n") catch return error.InvalidBundle;
        self.send(w.buffered());
    }

    /// The files as a POSIX ustar archive, each 0600: none can run before the script checked it.
    /// Once the session takes no more, no file is read and nothing is reported.
    fn sendArchive(self: *Push) InstallError!void {
        var sent: std.EnumArray(InstallPhase, u64) = .initFill(0);
        var phase: ?InstallPhase = null;
        for (payload_files, self.bundle.files) |payload, file| {
            const total = self.bundle.totals.get(payload.phase);
            if (phase != payload.phase) self.report(payload.phase, 0, total);
            phase = payload.phase;
            self.send(&tar.buildFileHeader(payload.name, 0o600, file.size, 0));
            if (self.send_failed) return;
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
            if (self.send_failed) return;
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
        // Another Mac was faster. What it put there is judged as what was there before.
        if (self.reason == .changed_meanwhile) {
            _ = try self.settledBySight();
            if (self.there) self.reason = null;
        }
        var res: InstallResult = .{ .outcome = if (self.there)
            .ok
        else if (self.said_service_failed)
            .service_start_failed
        else if (self.reason != null)
            .failed
        else if (self.mismatch != null)
            .hash_mismatch
        else if (self.said_ok)
            .ok
        else if ((self.sent_all or self.putting_back) and self.detail == null and (code == null or code == 255))
            .unfinished
        else if (code == 255)
            .unreachable_host
        else
            .failed };
        errdefer res.deinit(self.gpa);
        res.kept_data_dir = handOver(&self.own_data);
        switch (res.outcome) {
            .hash_mismatch => {
                res.failed_file = handOver(&self.mismatch);
                return res;
            },
            .service_start_failed => {
                res.reason = self.reason;
                if (self.reason == .went_back) if (self.lastSeen()) |seen| if (seen.releases.served) |v| {
                    res.found_version = try self.gpa.dupe(u8, v.version);
                };
                res.journal_command = try std.fmt.allocPrint(self.gpa, "ssh {s} journalctl --user -u ravine-engine -n 40", .{self.opts.ssh_target});
            },
            .ok => {
                self.report(.service, 1, 1);
                if (self.there) {
                    res.remote_ravine_path = handOver(&self.at);
                    res.remote_data_dir = handOver(&self.data);
                    return res;
                }
            },
            .unreachable_host, .failed => {
                res.reason = self.reason;
                if (self.reason == .newer_installed) {
                    res.found_version = try self.gpa.dupe(u8, self.lastSeen().?.releases.shown(.newer).?.version);
                }
                res.detail = handOver(&self.detail);
                if (res.detail == null) {
                    if (self.reason) |reason| {
                        res.detail = try self.gpa.dupe(u8, reason.sentence());
                    } else if (self.reader.timed_out) res.detail = try self.gpa.dupe(u8, timed_out_detail);
                }
                return res;
            },
            .unfinished => {
                const reason: Reason = if (self.putting_back) .putting_back else .unfinished;
                res.reason = reason;
                res.detail = try self.gpa.dupe(u8, reason.sentence());
                return res;
            },
        }
        if (self.home) |home| res.remote_ravine_path = try std.fmt.allocPrint(self.gpa, "{s}/.local/bin/ravine", .{std.mem.trimEnd(u8, home, "/")});
        res.remote_data_dir = handOver(&self.data);
        res.detail = handOver(&self.detail);
        if (res.detail == null) if (res.reason) |reason| {
            res.detail = try self.gpa.dupe(u8, reason.sentence());
        };
        return res;
    }
};

/// What is said of a server whose engine is of a release that cannot be read.
fn unknownDetail(gpa: std.mem.Allocator, active: bool, version: []const u8) error{OutOfMemory}![]u8 {
    return if (active) std.fmt.allocPrint(gpa, engine_unknown_detail, .{version}) else std.fmt.allocPrint(gpa, engine_unknown_stopped_detail, .{version});
}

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

    var words: [script_words_max][]const u8 = undefined;
    const ran = (try remote.runBounded(gpa, ssh_z, opts.ssh_target, scriptCommand(&words, null, opts.remote_data_dir, false), .{
        .connect_timeout_s = opts.connect_timeout_s,
        .total_timeout_ms = opts.limit_ms,
        .input = uninstall_script,
        .stdout_max = output_max,
    })) orelse return .{ .outcome = .unreachable_host };
    defer ran.deinit(gpa);
    switch (ran.ended) {
        .exited => |code| if (code == 255) return .{ .outcome = .unreachable_host } else if (code != 0) {
            const reason = std.meta.stringToEnum(Reason, saidAfter(ran.stdout, "RAVINE_WHY ") orelse "");
            return failedUninstall(gpa, saidAfter(ran.stdout, "RAVINE_ERR "), if (reason == .busy or reason == .no_flock) reason else null);
        },
        .signalled, .gone => return failedUninstall(gpa, if (ran.timed_out) timed_out_detail else null, null),
    }

    var res: UninstallResult = .{ .outcome = .failed };
    errdefer res.deinit(gpa);
    var lines = std.mem.splitScalar(u8, ran.stdout, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        if (std.mem.eql(u8, line, "RAVINE_UNINSTALLED")) res.outcome = .ok;
        if (std.mem.startsWith(u8, line, "DATA=")) try replaceDupe(gpa, &res.kept_data_dir, line["DATA=".len..]);
        // The last value said of a thing is the one that holds.
        for ([_]struct { []const u8, *bool }{
            .{ "REMOVED_SERVICE=", &res.removed_service },
            .{ "REMOVED_BIN=", &res.removed_bin },
            .{ "REMOVED_LIB=", &res.removed_lib },
        }) |named| {
            const prefix, const removed = named;
            if (std.mem.startsWith(u8, line, prefix)) removed.* = std.mem.eql(u8, line[prefix.len..], "1");
        }
    }
    if (res.outcome == .ok) return res;
    // An output without the script's own last word is no report of what was removed.
    res.deinit(gpa);
    return .{ .outcome = .failed };
}

fn failedUninstall(gpa: std.mem.Allocator, why: ?[]const u8, reason: ?Reason) error{OutOfMemory}!UninstallResult {
    return .{ .outcome = .failed, .detail = if (why) |text| try gpa.dupe(u8, text) else null, .reason = reason };
}

/// What follows the word `prefix` in the first line of a script's output that begins with it.
fn saidAfter(stdout: []const u8, prefix: []const u8) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, stdout, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (std.mem.startsWith(u8, line, prefix)) return line[prefix.len..];
    }
    return null;
}

/// Removes the three fixed user-owned Ravine install paths locally under `home_dir` without sudo,
/// leaving `remote_data_dir` (or `<home_dir>/.local/share/ravine`) completely untouched.
pub fn uninstallLocal(gpa: std.mem.Allocator, home_dir: []const u8, remote_data_dir: ?[]const u8) UninstallError!UninstallResult {
    return uninstallLocalWith(gpa, home_dir, remote_data_dir, if (builtin.os.tag == .linux and systemctlPath() != null) runUserSystemctl else null);
}

/// Runs systemctl with these words: what it printed, in `out`, or null when it failed or did not run.
const Systemctl = *const fn (words: []const [:0]const u8, out: []u8) ?[]const u8;

/// `uninstallLocal`, told how the user's systemd is asked; null where there is none.
fn uninstallLocalWith(gpa: std.mem.Allocator, home_dir: []const u8, remote_data_dir: ?[]const u8, systemctl: ?Systemctl) UninstallError!UninstallResult {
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

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var lib_buf: sys.PathBuf = undefined;
    const lib_z = try sys.pathZ(&lib_buf, "{s}/.local/lib/ravine", .{home_clean});
    const lib_real = (try Route.of(arena.allocator(), lib_z)).end;
    const route = try Route.of(arena.allocator(), kept_data);
    var unit_buf: sys.PathBuf = undefined;
    const unit_z = try sys.pathZ(&unit_buf, "{s}/.config/systemd/user/ravine-engine.service", .{home_clean});
    const keeps_unit = try route.passesFile(arena.allocator(), unit_z);
    var bin_buf: sys.PathBuf = undefined;
    const bin_z = try sys.pathZ(&bin_buf, "{s}/.local/bin/ravine", .{home_clean});
    const keeps_bin = try route.passesFile(arena.allocator(), bin_z);

    // As the script does: held until this ends, so that no install puts everything back meanwhile.
    var waiting: std.ArrayList([]const u8) = .empty;
    var lock = try lockInstalls(arena.allocator(), home_clean, lib_z, &waiting);
    defer lock.release();

    // Asked before the engine is stopped too: what cannot be told then stops nothing.
    expectNoEngine(kept_data) catch |err| switch (err) {
        error.EngineRunning => {},
        else => return err,
    };
    if (systemctl) |run| {
        try expectAlone(&lock, home_clean);
        if (try stopService(arena.allocator(), run, lib_real)) |found| {
            const detail = try switch (found) {
                .engine => |pid| std.fmt.allocPrint(gpa, "the engine is still running as process {d}, and systemctl --user did not answer to stop it, so nothing was removed. Run kill {d}, then run this again.", .{ pid, pid }),
                .maybe => |pid| std.fmt.allocPrint(gpa, "systemctl --user did not answer, and a ravine-engine runs as process {d}; if it is this install's, stop it with kill {d}. Nothing was removed. Run this again once it has ended.", .{ pid, pid }),
            };
            gpa.free(kept_data);
            return .{ .outcome = .failed, .detail = detail };
        }
    }
    try expectNoEngine(kept_data);

    var res: UninstallResult = .{ .outcome = .ok };
    if (!keeps_unit and try kindAt(unit_z) != null) {
        try expectAlone(&lock, home_clean);
        try sys.unlink(unit_z);
        res.removed_service = true;
    }
    // With the unit goes the mark of an install that was cut: there is none to end any more.
    if (lock.fd >= 0) try dropMark(arena.allocator(), home_clean);

    if (systemctl) |run| {
        var out: [64]u8 = undefined;
        _ = run(&.{ "systemctl", "--user", "daemon-reload" }, &out);
    }

    if (!keeps_bin and try kindAt(bin_z) == .symlink) {
        var target_buf: [sys.path_max]u8 = undefined;
        const n = std.math.cast(usize, c.readlink(bin_z.ptr, &target_buf, target_buf.len)) orelse 0;
        if (n < target_buf.len and pointsInto(target_buf[0..n], lib_z)) {
            try expectAlone(&lock, home_clean);
            try sys.unlink(bin_z);
            res.removed_bin = true;
        }
    }
    try expectAlone(&lock, home_clean);
    for (waiting.items) |name| {
        if (try takeStage(arena.allocator(), lib_z, lib_real, &route, name)) res.removed_lib = true;
    }
    if (lock.fd >= 0 and try kindAt(lib_z) == .directory and try removePrograms(gpa, lib_z, lib_real, &route)) res.removed_lib = true;
    res.kept_data_dir = kept_data;
    return res;
}

/// Removes the mark of an install that was cut, and what is left of one under another name, from the
/// directory of the lock. What no install puts in one stays.
fn dropMark(arena: std.mem.Allocator, home: []const u8) UninstallError!void {
    const name = ".ravine-before";
    const lib = try std.fmt.allocPrintSentinel(arena, "{s}/.local/lib", .{home}, 0);
    const entries = sys.listDir(arena, lib) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.NameTooLong => error.NameTooLong,
        error.NotFound, error.AccessDenied, error.OpenFailed, error.AlreadyExists => error.WriteFailed,
    };
    // And what was to take the place of the unit and the link.
    for ([_][2][]const u8{ .{ ".config/systemd/user", ".ravine-engine.service.tmp." }, .{ ".local/bin", ".ravine.tmp." } }) |at| {
        const dir = try std.fmt.allocPrintSentinel(arena, "{s}/{s}", .{ home, at[0] }, 0);
        const there = sys.listDir(arena, dir) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            // Without the directory, or a way into it, no install left anything there to take.
            error.NameTooLong, error.NotFound, error.AccessDenied, error.OpenFailed, error.AlreadyExists => continue,
        };
        for (there) |entry| {
            if (!std.mem.startsWith(u8, entry, at[1])) continue;
            const path = try std.fmt.allocPrintSentinel(arena, "{s}/{s}", .{ dir, entry }, 0);
            const kind = try kindAt(path) orelse continue;
            if (kind != .directory) try sys.unlink(path);
        }
    }
    for (entries) |entry| {
        if (!std.mem.startsWith(u8, entry, name)) continue;
        if (entry.len > name.len and entry[name.len] != '.') continue;
        const mark = try std.fmt.allocPrintSentinel(arena, "{s}/{s}", .{ lib, entry }, 0);
        if (try kindAt(mark) != .directory) continue;
        // The unit it put in place goes last: a mark without the others says that there was none.
        for ([_][]const u8{ "started", "elsewhere", "link", "unit", "tried-link", "tried" }) |file| {
            for ([_][]const u8{ "", ".new" }) |end| {
                const path = try std.fmt.allocPrintSentinel(arena, "{s}/{s}{s}", .{ mark, file, end }, 0);
                const kind = try kindAt(path) orelse continue;
                if (kind != .directory) try sys.unlink(path);
            }
        }
        _ = removedEmpty(mark);
    }
}

/// Takes the lock of installs and uninstalls, unless an install that has all its files is still
/// finishing: one has the lock from the moment they go in place, and a directory `.ready-` in `lib`
/// until then. The directories of those that still wait for their files are added to `waiting`: see
/// `takeStage`. All of it is `arena`'s.
fn lockInstalls(arena: std.mem.Allocator, home: []const u8, lib: [:0]const u8, waiting: *std.ArrayList([]const u8)) UninstallError!sys.FileLock {
    var path_buf: sys.PathBuf = undefined;
    const parent = try sys.pathZ(&path_buf, "{s}/.local/lib", .{home});
    // Nothing is installed, and there is nowhere for the lock: see `expectAlone`.
    if (try kindAt(parent) == null) return .{};
    var lock = sys.FileLock.acquire(try sys.pathZ(&path_buf, "{s}/.local/lib/.ravine-install.lock", .{home}), false) catch |err| return switch (err) {
        error.AlreadyLocked => error.InstallRunning,
        error.NameTooLong => error.NameTooLong,
        error.LockFailed => error.WriteFailed,
    };
    errdefer lock.release();
    const names = sys.listDir(arena, lib) catch |err| return switch (err) {
        error.NotFound => lock,
        error.OutOfMemory => error.OutOfMemory,
        error.NameTooLong => error.NameTooLong,
        error.AccessDenied, error.OpenFailed, error.AlreadyExists => error.WriteFailed,
    };
    for ([_][]const u8{ ".staging-", ".ready-" }) |prefix| for (names) |name| {
        if (!std.mem.startsWith(u8, name, prefix)) continue;
        const pid = leftBy(name) orelse continue;
        if (isGone(pid) or !runsInstall(pid, name[prefix.len..std.mem.lastIndexOfScalar(u8, name, '-').?])) continue;
        if (std.mem.eql(u8, prefix, ".ready-")) return error.InstallRunning;
        try waiting.append(arena, name);
    };
    return lock;
}

/// Takes from an install that waits for its files the directory `name` of `lib` it puts them in: it
/// may wait for hours after its connection was lost, and ends once it goes on and finds it gone. Taken
/// by a rename, as an install that has its files makes one too: only one of the two is made. False
/// when it has them by now: it waits for the lock, and is whole once this uninstall ends.
fn takeStage(arena: std.mem.Allocator, lib: [:0]const u8, lib_real: []const u8, route: *const Route, name: []const u8) UninstallError!bool {
    if (route.passes(try std.fmt.allocPrint(arena, "{s}/{s}", .{ lib_real, name }))) return false;
    var from_buf: sys.PathBuf = undefined;
    const from = try sys.pathZ(&from_buf, "{s}/{s}", .{ lib, name });
    var to_buf: sys.PathBuf = undefined;
    const to = try sys.pathZ(&to_buf, "{s}/.gone-{s}", .{ lib, name[".staging-".len..] });
    if (try kindAt(from) != .directory or try kindAt(to) != null) return false;
    sys.rename(from, to) catch |err| switch (err) {
        error.WriteFailed => return false,
    };
    try takeFiles(to);
    return true;
}

/// Removes from the directory `dir` every file an install puts in one of its own, and `dir` when
/// nothing else is in it.
fn takeFiles(dir: [:0]const u8) UninstallError!void {
    for (install_files) |file| {
        var file_buf: sys.PathBuf = undefined;
        const at = try sys.pathZ(&file_buf, "{s}/{s}", .{ dir, file });
        if (try kindAt(at) != .directory) try sys.unlink(at);
    }
    _ = removedEmpty(dir);
}

/// Fails when an install came since `lockInstalls` found no place for a lock: one makes that place.
/// Asked before the engine is stopped and before each thing is removed.
fn expectAlone(lock: *const sys.FileLock, home: []const u8) UninstallError!void {
    if (lock.fd >= 0) return;
    var path_buf: sys.PathBuf = undefined;
    if (try kindAt(try sys.pathZ(&path_buf, "{s}/.local/lib", .{home})) != null) return error.InstallRunning;
}

/// Whether the live process `pid` may be an install of `version`, by the words one is run with: it
/// may only have the number of one that is no more.
fn runsInstall(pid: c.pid_t, version: []const u8) bool {
    var words_buf: [4096]u8 = undefined;
    const words = readProc(&words_buf, pid, "cmdline") orelse return true;
    var want_buf: [version_max + 8]u8 = undefined;
    const want = std.fmt.bufPrint(&want_buf, "-s\x00--\x00{s}\x00", .{version}) catch return true;
    return std.mem.indexOf(u8, words, want) != null;
}

/// Stops the user's service of the engine, and has systemd say that it is stopped. When it does not
/// answer, the processes tell: the engine that still runs from the programs' directory, whose real
/// path is `lib_real`, is returned.
fn stopService(arena: std.mem.Allocator, run: Systemctl, lib_real: []const u8) UninstallError!?Found {
    var out: [256]u8 = undefined;
    // A service whose unit has no file any more cannot be disabled, and can be stopped.
    if (run(&.{ "systemctl", "--user", "disable", "--now", "ravine-engine.service" }, &out) == null) {
        _ = run(&.{ "systemctl", "--user", "stop", "ravine-engine.service" }, &out);
    }
    const shown = run(&.{ "systemctl", "--user", "show", "-p", "LoadState", "-p", "ActiveState", "ravine-engine.service" }, &out) orelse "";
    var lines = std.mem.splitScalar(u8, shown, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "ActiveState=")) continue;
        const state = line["ActiveState=".len..];
        if (std.mem.eql(u8, state, "inactive") or std.mem.eql(u8, state, "failed")) return null;
        return error.EngineRunning;
    }
    return findEngine(arena, lib_real);
}

/// A process that is this install's engine, or one that may be another's.
const Found = union(enum) { engine: c.pid_t, maybe: c.pid_t };

/// The process of an engine of this user started from the programs' directory, whose real path is
/// `lib_real`; null when there is none, an error when the processes cannot all be seen. An engine keeps
/// what it runs from its own user (`/proc/<pid>/exe`): the command line tells, unless it is no whole
/// path.
fn findEngine(arena: std.mem.Allocator, lib_real: []const u8) UninstallError!?Found {
    var maybe: ?Found = null;
    var buf: [4096]u8 = undefined;
    // A system may show a user no process but their own, and then not this one of theirs.
    _ = readProc(&buf, 1, "comm") orelse return error.EngineUnknown;
    const names = sys.listDir(arena, "/proc") catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.NotFound, error.AccessDenied, error.OpenFailed, error.AlreadyExists, error.NameTooLong => error.EngineUnknown,
    };
    var me_buf: [32]u8 = undefined;
    const me = std.fmt.bufPrint(&me_buf, "\nUid:\t{d}\t", .{sys.geteuid()}) catch return error.EngineUnknown;
    for (names) |name| {
        const pid = std.fmt.parseInt(c.pid_t, name, 10) catch continue;
        // One that ended meanwhile is none.
        if (!std.mem.eql(u8, readProc(&buf, pid, "comm") orelse continue, "ravine-engine\n")) continue;
        const status = readProc(&buf, pid, "status") orelse continue;
        if (std.mem.indexOf(u8, status, me) == null) continue;
        // One that ended and was not collected yet runs no more.
        if (std.mem.indexOf(u8, status, "\nState:\tZ") != null or std.mem.indexOf(u8, status, "\nState:\tX") != null) continue;
        const runs = std.mem.sliceTo(readProc(&buf, pid, "cmdline") orelse "", 0);
        if (runs.len == 0 or runs[0] != '/') {
            maybe = .{ .maybe = pid };
        } else if (isIn((try Route.of(arena, runs)).end, lib_real)) return .{ .engine = pid };
    }
    return maybe;
}

/// The start of the file `name` of the process `pid`; null when it does not read.
fn readProc(buf: []u8, pid: c.pid_t, name: []const u8) ?[]const u8 {
    var path_buf: sys.PathBuf = undefined;
    const fd = sys.open(sys.pathZ(&path_buf, "/proc/{d}/{s}", .{ pid, name }) catch return null, .read) catch return null;
    defer sys.close(fd);
    return buf[0 .. sys.readFull(fd, buf) catch return null];
}

/// Fails unless no engine runs with the data directory `data`: one holds a lock on it for as long as
/// it runs, whoever started it.
fn expectNoEngine(data: []const u8) UninstallError!void {
    var real_buf: [sys.path_max]u8 = undefined;
    var path_buf: sys.PathBuf = undefined;
    // The directory itself: the path given may end with a link to it.
    const real = sys.realpath(try sys.pathZ(&path_buf, "{s}", .{data}), &real_buf) catch |err| switch (err) {
        error.NotFound => return,
        error.AccessDenied, error.OpenFailed, error.AlreadyExists, error.NameTooLong => return error.EngineUnknown,
    };
    const fd = sys.openDir(try sys.pathZ(&path_buf, "{s}", .{real})) catch return error.EngineUnknown;
    defer sys.close(fd);
    sys.lockExclusive(fd) catch |err| return switch (err) {
        error.AlreadyLocked => error.EngineRunning,
        error.LockFailed => error.EngineUnknown,
    };
}

/// The way to a path as the system goes it, each link on it followed.
const Route = struct {
    /// Every place it passes, links as themselves.
    places: []const []const u8,
    /// Where it ends; where nothing is, the path goes on as it is given.
    end: []const u8,

    /// The way to the absolute path `path`, or an error when what is at a place cannot be told.
    fn of(arena: std.mem.Allocator, path: []const u8) error{ DataUnknown, OutOfMemory }!Route {
        var places: std.ArrayList([]const u8) = .empty;
        var at: []const u8 = "";
        var rest = path;
        var links: usize = 0;
        while (rest.len > 0) {
            const cut = std.mem.indexOfScalar(u8, rest, '/') orelse rest.len;
            const name = rest[0..cut];
            rest = rest[@min(cut + 1, rest.len)..];
            if (name.len == 0 or std.mem.eql(u8, name, ".")) continue;
            if (std.mem.eql(u8, name, "..")) {
                at = parentOf(at);
                continue;
            }
            at = try std.fmt.allocPrint(arena, "{s}/{s}", .{ at, name });
            try places.append(arena, at);
            var path_buf: sys.PathBuf = undefined;
            const at_z = sys.pathZ(&path_buf, "{s}", .{at}) catch |err| switch (err) {
                error.NameTooLong => return error.DataUnknown,
            };
            const kind = kindAt(at_z) catch |err| switch (err) {
                error.NameTooLong, error.WriteFailed => return error.DataUnknown,
            } orelse {
                if (rest.len > 0) at = try std.fmt.allocPrint(arena, "{s}/{s}", .{ at, rest });
                break;
            };
            if (kind != .symlink) continue;
            links += 1;
            var target_buf: [sys.path_max]u8 = undefined;
            const n = std.math.cast(usize, c.readlink(at_z.ptr, &target_buf, target_buf.len)) orelse return error.DataUnknown;
            if (n == 0 or n == target_buf.len or links > 40) return error.DataUnknown;
            at = if (target_buf[0] == '/') "" else parentOf(at);
            rest = try std.fmt.allocPrint(arena, "{s}/{s}", .{ target_buf[0..n], rest });
        }
        return .{ .places = places.items, .end = at };
    }

    fn parentOf(at: []const u8) []const u8 {
        return at[0 .. std.mem.lastIndexOfScalar(u8, at, '/') orelse 0];
    }

    /// `passes` of the file or link at `path`, wherever the directory it is in really is.
    fn passesFile(self: *const Route, arena: std.mem.Allocator, path: []const u8) error{ DataUnknown, OutOfMemory }!bool {
        const dir = try Route.of(arena, parentOf(path));
        return self.passes(try std.fmt.allocPrint(arena, "{s}/{s}", .{ dir.end, std.fs.path.basenamePosix(path) }));
    }

    /// Whether it goes through the place `dir`, or ends there.
    fn passes(self: *const Route, dir: []const u8) bool {
        for (self.places) |place| if (isIn(place, dir)) return true;
        return false;
    }
};

/// Every file an install puts in a directory of its own, in the order they are removed: the bundle's,
/// and while it is under way their list. The engine goes last: a version's directory is known by it.
const install_files = [_][]const u8{ "ravine", "ravine-helper", "libkrun.so", "gvproxy", "vmlinux", ".manifest", "ravine-engine" };

comptime {
    std.debug.assert(install_files.len == payload_files.len + 1);
    for (payload_files) |payload| {
        for (install_files) |file| {
            if (std.mem.eql(u8, file, payload.name)) break;
        } else unreachable;
    }
}

/// Removes from the programs' directory `lib`, whose real path is `lib_real`, the files installs put
/// there, the directories they were in, and `lib` when nothing else is left. A directory on the way
/// to the data directory is left whole. Whether anything was removed.
fn removePrograms(gpa: std.mem.Allocator, lib: [:0]const u8, lib_real: []const u8, route: *const Route) UninstallError!bool {
    const found = sys.listDir(gpa, lib) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.NameTooLong => error.NameTooLong,
        error.NotFound, error.AccessDenied, error.OpenFailed, error.AlreadyExists => error.WriteFailed,
    };
    defer sys.freeNames(gpa, found);
    var removed = false;
    for (found) |name| {
        var entry_buf: sys.PathBuf = undefined;
        const entry = try sys.pathZ(&entry_buf, "{s}/{s}", .{ lib, name });
        if (try kindAt(entry) != .directory) continue;
        var real_buf: sys.PathBuf = undefined;
        if (route.passes(try sys.pathZ(&real_buf, "{s}/{s}", .{ lib_real, name }))) continue;
        if (leftBy(name)) |pid| {
            // What an install left goes whole or not at all.
            const only_files = sys.filesAmong(entry, &install_files) catch |err| switch (err) {
                error.NotFound, error.AccessDenied, error.OpenFailed, error.AlreadyExists, error.NameTooLong => continue,
            } != null;
            if (!only_files or !isGone(pid)) continue;
        } else {
            var program_buf: sys.PathBuf = undefined;
            if (name[0] == '.') continue;
            if (try kindAt(try sys.pathZ(&program_buf, "{s}/ravine-engine", .{entry})) != .file) {
                // An uninstall that was cut may have left a version's directory empty.
                if (std.ascii.isDigit(name[0]) and removedEmpty(entry)) removed = true;
                continue;
            }
        }
        try takeFiles(entry);
        removed = true;
    }
    return (!route.passes(lib_real) and removedEmpty(lib)) or removed;
}

/// Whether the directory `path` was removed: one that holds anything stays.
fn removedEmpty(path: [:0]const u8) bool {
    sys.rmdir(path) catch |err| switch (err) {
        error.WriteFailed => return false,
    };
    return true;
}

/// The process that left the directory `name`, when it is one an install names with one of these
/// words, its version and its process.
fn leftBy(name: []const u8) ?c.pid_t {
    const rest = for ([_][]const u8{ ".staging-", ".ready-", ".gone-", ".old-" }) |prefix| {
        if (std.mem.startsWith(u8, name, prefix)) break name[prefix.len..];
    } else return null;
    const dash = std.mem.lastIndexOfScalar(u8, rest, '-') orelse return null;
    const digits = rest[dash + 1 ..];
    if (!validVersion(rest[0..dash]) or !isDigits(digits) or digits[0] == '0') return null;
    return std.fmt.parseInt(c.pid_t, digits, 10) catch null;
}

/// Whether no process of this user is `pid`: none with that number ran an install here.
fn isGone(pid: c.pid_t) bool {
    if (c.kill(pid, @fromBackingInt(@intCast(0))) == 0) return false;
    return switch (c.errno(@as(c_int, -1))) {
        .SRCH, .PERM => true,
        else => false,
    };
}

/// Whether `path` is the directory `dir` or under it.
fn isIn(path: []const u8, dir: []const u8) bool {
    return std.mem.startsWith(u8, path, dir) and (path.len == dir.len or path[dir.len] == '/');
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

/// Whether the absolute link target `target` is under the directory `dir`, with no `..` that leaves
/// it, however many slashes either has where one is meant.
fn pointsInto(target: []const u8, dir: []const u8) bool {
    if (target.len == 0 or target[0] != '/') return false;
    var parts = std.mem.tokenizeScalar(u8, target, '/');
    var wanted = std.mem.tokenizeScalar(u8, dir, '/');
    while (wanted.next()) |want| {
        if (!std.mem.eql(u8, parts.next() orelse return false, want)) return false;
    }
    if (parts.peek() == null) return false;
    while (parts.next()) |part| {
        if (std.mem.eql(u8, part, "..")) return false;
    }
    return true;
}

// ---------------------------------------------------------------------------------------------
// Internal helpers
// ---------------------------------------------------------------------------------------------

/// Reads a session's lines through one buffer, so that a marker and the lines that came with it are
/// each handed out. A line longer than `line_max` is cut to it, and is handed out once the rest of it
/// was read and passed over: the session is still saying it until then, and its end is never taken
/// for a line of its own.
const LineReader = struct {
    /// A line and its end fit, and room is left to read what is passed over.
    buf: [line_max + 512]u8 = undefined,
    pos: usize = 0,
    len: usize = 0,
    eof: bool = false,
    /// A wait on the session came to its deadline: nothing more is read of it.
    timed_out: bool = false,

    const line_max = 4096;

    /// The next line, without its end, until the next call; null at the end of the stream, or once
    /// `deadline` passed, whatever the session still says.
    fn nextLine(self: *LineReader, fd: sys.Fd, deadline: socket.Deadline) ?[]const u8 {
        while (true) {
            const held = self.buf[self.pos..self.len];
            const end = std.mem.indexOfScalar(u8, held, '\n');
            if (end != null or (self.eof and held.len > 0)) {
                const line = held[0 .. end orelse held.len];
                self.pos += line.len + @intFromBool(end != null);
                return std.mem.trimEnd(u8, line[0..@min(line.len, line_max)], "\r");
            }
            if (self.eof or self.timed_out) return null;
            const kept = held[0..@min(held.len, line_max)];
            std.mem.copyForwards(u8, &self.buf, kept);
            self.len = kept.len;
            self.pos = 0;
            if (!waitFor(fd, socket.poll_in, deadline)) {
                self.timed_out = true;
                return null;
            }
            const got = (socket.recvSome(fd, self.buf[self.len..]) catch |err| switch (err) {
                // A stream that cannot be read says no more.
                error.RecvFailed => 0,
            }) orelse continue;
            self.eof = got == 0;
            self.len += got;
        }
    }
};

/// Waits until `fd` is ready for `events`, or its session is over; false once `deadline` passed.
fn waitFor(fd: sys.Fd, events: i16, deadline: socket.Deadline) bool {
    while (true) {
        const wait_ms = deadline.remainingMs() catch return false;
        if (wait_ms == 0) return false;
        var fds = [_]socket.PollFd{.{ .fd = fd, .events = events, .revents = 0 }};
        const ready = socket.pollMany(&fds, wait_ms) catch return false;
        if (ready > 0) return true;
    }
}

/// The system's systemctl; null on one without systemd, where no service was installed.
fn systemctlPath() ?[:0]const u8 {
    for ([_][:0]const u8{ "/usr/bin/systemctl", "/bin/systemctl" }) |path| {
        if (c.access(path.ptr, c.X_OK) == 0) return path;
    }
    return null;
}

fn runUserSystemctl(args: []const [:0]const u8, out: []u8) ?[]const u8 {
    const bin = systemctlPath() orelse return null;
    var argv: [8]?[*:0]const u8 = @splat(null);
    if (args.len >= argv.len) return null;
    for (args, 0..) |a, i| argv[i] = a.ptr;
    const read_end, const write_end = sys.pipe() catch return null;
    defer sys.close(read_end);
    const started = proc.spawn(.{
        .path = bin,
        .argv = @ptrCast(&argv),
        .stdin = .dev_null,
        .stdout = .{ .fd = write_end },
        .stderr = .dev_null,
    });
    sys.close(write_end);
    const pid = started catch return null;
    // What it is asked prints less than `out`: more is no answer.
    const n = sys.readFull(read_end, out) catch out.len;
    const ended = proc.wait(pid);
    if (n == out.len) return null;
    return switch (ended) {
        .exited => |code| if (code == 0) out[0..n] else null,
        .signalled, .gone => null,
    };
}

// ---------------------------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------------------------

const testing = std.testing;
const testdir = @import("testdir.zig");

/// The first bytes of a program that is no script.
const elf = "\x7fELF";

/// A systemd of one service, whose state is in files of the directory it is given: `loaded`, the unit as it was
/// last read; `sub`, the service's state; `main`, the process it runs, which ends with the file
/// `up` it was started with. An engine whose file holds ENDS ends as soon as it runs.
const fake_systemd =
    \\T='{s}'
    \\echo "$*" >> "$T/systemctl.log"
    \\if [ -f "$T/systemctl.rc" ]; then . "$T/systemctl.rc"; fi
    \\UNIT="$HOME/.config/systemd/user/ravine-engine.service"
    \\if [ ! -f "$UNIT" ] && [ -f "$HOME/.local/share/systemd/user/ravine-engine.service" ]; then UNIT="$HOME/.local/share/systemd/user/ravine-engine.service"; fi
    \\if [ ! -f "$T/loaded" ] && [ -f "$UNIT" ]; then cat "$UNIT" > "$T/loaded"; fi
    \\RUNS=$(sed -n 's/^ExecStart=//p' "$T/loaded" 2>/dev/null | tail -n 1 | sed "s|%h|$HOME|g")
    \\stops() {{
    \\  if [ -f "$T/main" ]; then kill -9 "$(cat "$T/main")" 2>/dev/null; fi
    \\  rm -f "$T"/up.* "$T/main"
    \\  echo "$1" > "$T/sub"
    \\}}
    \\case "$2" in
    \\  daemon-reload) if [ -f "$UNIT" ]; then cat "$UNIT" "$UNIT.d"/*.conf > "$T/loaded" 2>/dev/null || true; else rm -f "$T/loaded"; fi ;;
    \\  restart)
    \\    stops failed
    \\    ENGINE=${{RUNS%% *}}
    \\    if [ ! -x "$ENGINE" ]; then exit 1; fi
    \\    if grep -q ENDS "$ENGINE"; then echo auto-restart > "$T/sub"; exit 0; fi
    \\    : > "$T/up.$$"
    \\    bash -c 'exec -a "$1" /bin/sh -c "while [ -e \"$2\" ]; do /bin/sleep 0.2; done"' x "$ENGINE" "$T/up.$$" </dev/null >/dev/null 2>&1 3>&- &
    \\    echo $! > "$T/main"
    \\    echo running > "$T/sub"
    \\    ;;
    \\  reset-failed) if [ "$(cat "$T/sub" 2>/dev/null)" = failed ]; then echo dead > "$T/sub"; fi ;;
    \\  stop|disable) if [ "$2" = stop ] || [ "$3" = --now ]; then stops dead; fi ;;
    \\  is-active) [ "$(cat "$T/sub" 2>/dev/null)" = running ] || exit 3 ;;
    \\  show)
    \\    SUB=$(cat "$T/sub" 2>/dev/null || echo dead)
    \\    case "$SUB" in running) IS=active ;; auto-restart) IS=activating ;; failed) IS=failed ;; *) IS=inactive ;; esac
    \\    for asked in "$@"; do
    \\      case "$asked" in
    \\        LoadState) echo LoadState=loaded ;;
    \\        ActiveState) echo "ActiveState=$IS" ;;
    \\        SubState) echo "SubState=$SUB" ;;
    \\        FragmentPath) if [ -f "$UNIT" ]; then echo "$UNIT"; fi ;;
    \\        DropInPaths) echo "$UNIT.d"/*.conf | grep -v '[*]' ;;
    \\        MainPID) echo "MainPID=$(cat "$T/main" 2>/dev/null || echo 0)" ;;
    \\        Environment) sed -n 's/^Environment=//p' "$T/loaded" 2>/dev/null ;;
    \\        ExecStart) if [ -n "$RUNS" ]; then echo "{{ path=${{RUNS%% *}} ; argv[]=$RUNS ; ignore_errors=no ; start_time=[n/a] ; pid=0 }}"; fi ;;
    \\      esac
    \\    done
    \\    ;;
    \\esac
    \\
;

/// Writes into `bin`, which is ahead in a server's path, the programs of a server where a service can
/// be started: `systemctl`, which keeps its state in `state`; `ask-engine`, for a `ravine` to run when
/// it is asked anything but its release, and which with the file `slow` of `state` ends as one does
/// that had no answer in time; a `sleep` that is short where an install waits for an engine; and a `sync` that flushes
/// nothing, as a Mac's flushes every disk whole.
pub fn writeFakeSystemd(bin: [:0]const u8, state: []const u8) !void {
    var body_buf: [8192]u8 = undefined;
    var path_buf: sys.PathBuf = undefined;
    _ = try remote.writeTestExecutable(bin, "systemctl", try std.fmt.bufPrint(&body_buf, "#!/bin/sh\n" ++ fake_systemd, .{state}), 0o755, &path_buf);
    _ = try remote.writeTestExecutable(bin, "ask-engine", try std.fmt.bufPrint(&body_buf, "#!/bin/sh\nif [ -e '{0s}/slow' ]; then exit 124; fi\n[ \"$(cat '{0s}/sub')\" = running ]\n", .{state}), 0o755, &path_buf);
    _ = try remote.writeTestExecutable(bin, "sync", "#!/bin/sh\nexit 0\n", 0o755, &path_buf);
    _ = try remote.writeTestExecutable(bin, "sleep", "#!/bin/sh\nif [ \"$1\" = 1 ]; then set -- 0.01; fi\nexec /bin/sleep \"$@\"\n", 0o755, &path_buf);
}

/// A server that is this machine: an ssh that runs the command here, in a home of the test's own
/// and with the programs of `bin` ahead of the system's. `systemctl` and `sudo` are always such
/// programs: the first is a systemd that starts what the unit names, the second writes down that
/// nothing may run it.
const Rig = struct {
    td: testdir.TestDir,
    home_buf: sys.PathBuf = undefined,
    home: [:0]const u8 = "",
    bin_buf: sys.PathBuf = undefined,
    bin: [:0]const u8 = "",
    bundle_buf: sys.PathBuf = undefined,
    bundle: [:0]const u8 = "",
    ssh_buf: sys.PathBuf = undefined,
    ssh: [:0]const u8 = "",

    /// Fills `rig`, which stays where it is: its paths point into it.
    fn make(rig: *Rig) !void {
        rig.* = .{ .td = try testdir.make() };
        errdefer rig.remove();
        rig.home = try sys.pathZ(&rig.home_buf, "{s}/home", .{rig.td.path()});
        rig.bin = try sys.pathZ(&rig.bin_buf, "{s}/bin", .{rig.td.path()});
        rig.bundle = try sys.pathZ(&rig.bundle_buf, "{s}/bundle", .{rig.td.path()});
        for ([_][:0]const u8{ rig.home, rig.bin, rig.bundle }) |dir| try sys.mkdirPrivate(dir);
        for (payload_files[1..]) |payload| {
            var buf: [64]u8 = undefined;
            try testdir.writeFile(rig.bundle, payload.name, try std.fmt.bufPrint(&buf, "{s}FAKE_PAYLOAD_OF_{s}_0123456789", .{ if (std.mem.eql(u8, payload.name, "ravine-engine")) elf else "", payload.name }));
        }
        try rig.bundleOf("0.2.0");
        try writeFakeSystemd(rig.bin, rig.td.path());
        // The real one, and its use written down. A Mac has none.
        const flock = if (sys.is_darwin) "if [ \"$1\" = --help ]; then echo ' -w, --timeout <secs>'; exit; fi\nexec /usr/bin/perl -e '" ++ mac_flock ++ "' -- \"$@\"" else "exec /usr/bin/flock \"$@\"";
        try rig.program("flock", "echo \"$*\" >> '{s}/flock.log'\n{s}\n", .{ rig.td.path(), flock });
        try rig.program("sudo", "touch '{s}/sudo.ran'\nexit 99\n", .{rig.td.path()});
        var body_buf: [512]u8 = undefined;
        // The number of the script's own process is left in `script`.
        const body = try std.fmt.bufPrint(&body_buf, "HOME='{s}'\nPATH='{s}:/usr/bin:/bin:/sbin'\nexport HOME PATH\nshift\necho $$ > '{s}/script'\nexec /bin/sh \"$@\"", .{ rig.home, rig.bin, rig.td.path() });
        rig.ssh = try remote.writeFakeSsh(rig.td.path(), "ssh", body, &rig.ssh_buf);
    }

    fn remove(rig: *Rig) void {
        rig.td.remove();
    }

    /// The bundle becomes the one of the release `version`.
    fn bundleOf(rig: *const Rig, version: []const u8) !void {
        var buf: [256]u8 = undefined;
        try testdir.writeFile(rig.bundle, "ravine", try std.fmt.bufPrint(&buf, "#!/bin/sh\nif [ \"$1\" != --version ]; then exec ask-engine; fi\necho 'ravine {s}, protocol 9'\n", .{version}));
    }

    /// Has the systemd of `rig` run `lines` before it does what it is asked, `$T` being the directory
    /// the home is in; nothing for no lines. `$2` is what it is asked.
    fn onSystemctl(rig: *const Rig, lines: []const u8) !void {
        try testdir.writeFile(rig.td.path(), "systemctl.rc", lines);
    }

    /// `flock` of util-linux, as far as the scripts use it.
    const mac_flock =
        \\use Fcntl ":flock"; my ($m, $w) = (LOCK_EX, -1);
        \\while (@ARGV && $ARGV[0] =~ /^-/) {
        \\  my $o = shift; $m = LOCK_SH if $o eq "-s"; $w = 0 if $o eq "-n"; $w = shift if $o eq "-w";
        \\}
        \\my $t = shift; my $f;
        \\if ($t =~ /^[0-9]+$/) { open($f, "<&=", $t) or exit 66 } else { sysopen($f, $t, O_RDONLY) or exit 66 }
        \\$SIG{ALRM} = sub { exit 1 }; alarm $w if $w > 0;
        \\flock($f, $w == 0 ? $m | LOCK_NB : $m) or exit 1; alarm 0;
        \\exit(@ARGV ? system(@ARGV) >> 8 : 0);
    ;

    /// Puts the script `body` ahead of the system's program `name`.
    fn program(rig: *const Rig, name: []const u8, comptime body: []const u8, args: anytype) !void {
        var body_buf: [2048]u8 = undefined;
        var path_buf: sys.PathBuf = undefined;
        _ = try remote.writeTestExecutable(rig.bin, name, try std.fmt.bufPrint(&body_buf, "#!/bin/sh\n" ++ body, args), 0o755, &path_buf);
    }

    /// Makes the directory `path` of the home, and those it is in.
    fn mkdirs(rig: *const Rig, path: []const u8) !void {
        var end: usize = 0;
        while (end < path.len) {
            end = std.mem.indexOfScalarPos(u8, path, end + 1, '/') orelse path.len;
            var buf: sys.PathBuf = undefined;
            try sys.mkdirPrivate(try sys.pathZ(&buf, "{s}/{s}", .{ rig.home, path[0..end] }));
        }
    }

    /// Writes `bytes` as the file `name` of the directory `dir` of the home, made when missing.
    fn write(rig: *const Rig, dir: []const u8, name: []const u8, bytes: []const u8) !void {
        try rig.mkdirs(dir);
        var buf: sys.PathBuf = undefined;
        try testdir.writeFile(try sys.pathZ(&buf, "{s}/{s}", .{ rig.home, dir }), name, bytes);
    }

    fn install(rig: *const Rig, gpa: std.mem.Allocator) !InstallResult {
        return installServer(gpa, .{ .ssh_target = "me@gpu-box", .version = "0.2.0", .local_protocol = 9, .bundle_dir = rig.bundle, .ssh_path = rig.ssh });
    }

    /// As `install`, and the same release is put there again, as `ravine server update` does.
    fn reinstall(rig: *const Rig, gpa: std.mem.Allocator) !InstallResult {
        return installServer(gpa, .{ .ssh_target = "me@gpu-box", .version = "0.2.0", .local_protocol = 9, .bundle_dir = rig.bundle, .ssh_path = rig.ssh, .replace_same = true });
    }

    fn check(rig: *const Rig, gpa: std.mem.Allocator) !CheckResult {
        return checkServer(gpa, .{ .ssh_target = "me@gpu-box", .local_version = "0.2.0", .local_protocol = 9, .ssh_path = rig.ssh });
    }

    fn uninstall(rig: *const Rig, gpa: std.mem.Allocator) !UninstallResult {
        return uninstallServer(gpa, .{ .ssh_target = "me@gpu-box", .ssh_path = rig.ssh });
    }

    /// Nothing is at `path` of the home.
    fn expectNone(rig: *const Rig, path: []const u8) !void {
        var buf: sys.PathBuf = undefined;
        try testing.expectError(error.NotFound, sys.stat(try sys.pathZ(&buf, "{s}/{s}", .{ rig.home, path })));
    }

    /// The file at `path` of the home holds `want`.
    fn expectFile(rig: *const Rig, path: []const u8, want: []const u8) !void {
        var buf: sys.PathBuf = undefined;
        const got = try sys.readFileAlloc(testing.allocator, try sys.pathZ(&buf, "{s}/{s}", .{ rig.home, path }), 4096);
        defer testing.allocator.free(got);
        try testing.expectEqualStrings(want, got);
    }

    /// The directory `path` of the home holds the bundle's files.
    fn expectBundled(rig: *const Rig, path: []const u8) !void {
        for (payload_files) |payload| {
            var buf: sys.PathBuf = undefined;
            const want = try sys.readFileAlloc(testing.allocator, try sys.pathZ(&buf, "{s}/{s}", .{ rig.bundle, payload.name }), 4096);
            defer testing.allocator.free(want);
            var name_buf: [128]u8 = undefined;
            try rig.expectFile(try std.fmt.bufPrint(&name_buf, "{s}/{s}", .{ path, payload.name }), want);
        }
    }

    /// Puts the release `version` in the programs' directory of the home, with a service that starts
    /// it, and starts it unless `stopped`. A server says one line of itself: `line`.
    fn serveRelease(rig: *const Rig, version: []const u8, stopped: bool) !void {
        var dir_buf: [128]u8 = undefined;
        var line_buf: [128]u8 = undefined;
        try writeRelease(rig, try std.fmt.bufPrint(&dir_buf, lib_path ++ "/{s}", .{version}), try std.fmt.bufPrint(&line_buf, "ravine {s}, protocol 9", .{version}));
        var unit_buf: [256]u8 = undefined;
        try rig.write(".config/systemd/user", "ravine-engine.service", try std.fmt.bufPrint(&unit_buf, unit_of, .{version}));
        if (!stopped) try rig.shell("systemctl --user daemon-reload; systemctl --user restart ravine-engine.service", .{});
    }

    /// The unit of a release, as far as the tests read it.
    const unit_of = "[Service]\nExecStart=%h/" ++ lib_path ++ "/{s}/ravine-engine --driver helper\n";

    /// Has another Mac's install be whole by the time the first file of this one is hashed: `unit` is
    /// the service then, and runs.
    fn overtake(rig: *const Rig, unit: []const u8) !void {
        try testdir.writeFile(rig.td.path(), "their-unit", unit);
        try rig.program("sha256sum",
            \\if [ ! -e '{0s}/came' ]; then
            \\  cat '{0s}/their-unit' > "$HOME/{1s}"
            \\  systemctl --user daemon-reload && systemctl --user restart ravine-engine.service
            \\  rm -f '{0s}/systemctl.log'
            \\  : > '{0s}/came'
            \\fi
            \\if [ -x /usr/bin/sha256sum ]; then exec /usr/bin/sha256sum "$@"; fi
            \\exec /usr/bin/shasum -a 256 "$@"
            \\
        , .{ rig.td.path(), unit_path });
    }

    /// Runs `line` on the server.
    fn shell(rig: *const Rig, comptime line: []const u8, args: anytype) !void {
        var line_buf: [1024]u8 = undefined;
        const ran = (try remote.runBounded(testing.allocator, rig.ssh, "me@gpu-box", &.{ "sh", "-s" }, .{
            .connect_timeout_s = 10,
            .input = try std.fmt.bufPrint(&line_buf, "{{\n" ++ line ++ "\nexit\n}}\n", args),
            .stdout_max = output_max,
        })).?;
        defer ran.deinit(testing.allocator);
        try testing.expectEqual(remote.Ended{ .exited = 0 }, ran.ended);
    }

    /// `got` is the path `path` of the home.
    fn expectPath(rig: *const Rig, path: []const u8, got: []const u8) !void {
        var buf: sys.PathBuf = undefined;
        try testing.expectEqualStrings(try sys.pathZ(&buf, "{s}/{s}", .{ rig.home, path }), got);
    }

    /// The link at `path` of the home, in `buf`.
    fn linkAt(rig: *const Rig, path: []const u8, buf: *[sys.path_max]u8) ![]const u8 {
        var path_buf: sys.PathBuf = undefined;
        const n = c.readlink(try sys.pathZ(&path_buf, "{s}/{s}", .{ rig.home, path }), buf, buf.len);
        return buf[0 .. std.math.cast(usize, n) orelse return error.TestUnexpectedResult];
    }

    fn link(rig: *const Rig, target: [:0]const u8, path: []const u8) !void {
        var buf: sys.PathBuf = undefined;
        try testing.expectEqual(@as(c_int, 0), c.symlink(target, try sys.pathZ(&buf, "{s}/{s}", .{ rig.home, path })));
    }

    /// The whole of the log `name` beside the home; the caller frees it.
    fn log(rig: *const Rig, name: []const u8) ![]u8 {
        var buf: sys.PathBuf = undefined;
        return sys.readFileAlloc(testing.allocator, try sys.pathZ(&buf, "{s}/{s}", .{ rig.td.path(), name }), 16 * 1024);
    }
};

/// `uninstallLocal`, by a systemd of no user in which nothing runs.
fn uninstallHere(gpa: std.mem.Allocator, home: []const u8, data: ?[]const u8) UninstallError!UninstallResult {
    return uninstallLocalWith(gpa, home, data, struct {
        fn run(_: []const [:0]const u8, _: []u8) ?[]const u8 {
            return FakeSystemd.inactive;
        }
    }.run);
}

const bin_path = ".local/bin/ravine";
const lib_path = ".local/lib/ravine";
const unit_path = ".config/systemd/user/ravine-engine.service";
const data_path = ".local/share/ravine";

/// What `check_script` prints on a prepared Linux server with no Ravine, to its end marker. A line
/// put before the marker takes the place of the one of its name.
const prepared_server =
    \\RAVINE_CHECK_BEGIN
    \\os=Linux
    \\arch=x86_64
    \\distro=Ubuntu 26.04
    \\home=/home/me
    \\data_dir=/home/me/.local/share/ravine
    \\kvm_state=ok
    \\cow_state=ok
    \\cow_detail=XFS reflink
    \\linger_state=on
    \\ravine_path=
    \\ravine_version=
    \\service_active=no
    \\lib_exists=no
    \\
;
const check_end = "RAVINE_CHECK_END\n";

/// Checks a server whose ssh prints `output`, and keeps what it was given in `<name>.stdin` of `dir`.
fn checkOf(gpa: std.mem.Allocator, dir: [:0]const u8, name: []const u8, output: []const u8) !CheckResult {
    var body_buf: [1024]u8 = undefined;
    const body = try std.fmt.bufPrint(&body_buf, "cat > '{s}/{s}.stdin'\nprintf '%s' '{s}'", .{ dir, name, output });
    var ssh_buf: sys.PathBuf = undefined;
    return checkServer(gpa, .{
        .ssh_target = "me@gpu-box",
        .local_version = "0.2.0",
        .local_protocol = 9,
        .ssh_path = try remote.writeFakeSsh(dir, name, body, &ssh_buf),
    });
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
    // A build's date and time, one digit longer than the other's and past 32 bits.
    try testing.expectEqual(@as(?std.math.Order, .lt), compareSemver("0.2.0-dev.9999999999", "0.2.0-dev.10000000000"));
    try testing.expectEqual(@as(?std.math.Order, .lt), compareSemver("0.2.0-dev.20261222105359", "0.2.0-dev.x"));
    try testing.expectEqual(@as(?std.math.Order, null), compareSemver("not-a-ver", "0.2.0"));

    const pv1 = parseVersionLine("ravine 0.2.0, protocol 9\n").?;
    try testing.expectEqualStrings("0.2.0", pv1.version);
    try testing.expectEqual(@as(?u16, 9), pv1.protocol);

    const pv2 = parseVersionLine("0.1.4").?;
    try testing.expectEqualStrings("0.1.4", pv2.version);
    try testing.expectEqual(@as(?u16, null), pv2.protocol);

    // What a server reports names no directory: all that SemVer allows is read.
    for ([_][]const u8{ "0.2.0+build.2", "0.2.0-rc.1+20261222.sha-0f1e2d", "0.2.0-rc.1", "1.2.3-0.3.7+" ++ @as([64]u8, @splat('f')) }) |version| {
        var line_buf: [256]u8 = undefined;
        const line = try std.fmt.bufPrint(&line_buf, "ravine {s}, protocol 9", .{version});
        try testing.expectEqualStrings(version, parseVersionLine(line).?.version);
        try testing.expectEqual(std.mem.indexOfScalar(u8, version, '+') == null, validVersion(version));
    }
    try testing.expectEqual(@as(?std.math.Order, .eq), compareSemver("0.2.0+build.2", "0.2.0"));
    try testing.expectEqual(@as(?std.math.Order, .gt), compareSemver("0.2.20261222105359", "0.2.9999999999"));

    try testing.expect(parseVersionLine("usage: some other tool") == null);
    try testing.expect(parseVersionLine("") == null);
}

test "invalid ssh_target, remote_data_dir, or version are rejected before running ssh" {
    const gpa = testing.allocator;
    var td = try testdir.make();
    defer td.remove();
    const root = td.path();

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
        .local_protocol = 9,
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
    var td = try testdir.make();
    defer td.remove();
    var res = try checkOf(gpa, td.path(), "ssh", prepared_server ++ check_end);
    defer res.deinit(gpa);

    try testing.expectEqual(Outcome.ready, res.outcome);
    try testing.expectEqual(Platform.linux, res.platform);
    try testing.expectEqualStrings("Linux", res.os_name);
    try testing.expectEqualStrings("x86_64", res.arch);
    try testing.expectEqualStrings("Ubuntu 26.04", res.distro);
    try testing.expectEqualStrings("/home/me", res.home_dir);
    try testing.expectEqualStrings("/home/me/.local/share/ravine", res.data_dir);
    try testing.expect(res.kvm_ok and res.cow_ok and res.linger_ok);
    try testing.expectEqualStrings("kvm group", res.kvm_detail);
    try testing.expectEqualStrings("XFS reflink", res.cow_detail);
    try testing.expectEqualStrings("on", res.linger_detail);
    try testing.expectEqual(@as(?[]u8, null), res.installed_version);
    try testing.expectEqual(@as(?[]u8, null), res.root_command);
    try testing.expectEqualStrings("~/.local/lib/ravine/0.2.0/", res.install_paths.lib_dir);
    try testing.expectEqualStrings("~/.local/bin/ravine", res.install_paths.bin_link);
    try testing.expectEqualStrings("~/.config/systemd/user/ravine-engine.service", res.install_paths.service_unit);

    // The exact compile-time constant script was sent on stdin, with zero interpolated target.
    var path_buf: sys.PathBuf = undefined;
    const sent = try sys.readFileAlloc(gpa, try sys.pathZ(&path_buf, "{s}/ssh.stdin", .{td.path()}), 64 * 1024);
    defer gpa.free(sent);
    try testing.expectEqualStrings(check_script, sent);
    try testing.expect(std.mem.indexOf(u8, sent, "me@gpu-box") == null);
}

test "checkServer: missing /dev/kvm and linger yields root_needed with exact single command and zero writes" {
    const Case = struct {
        output: []const u8,
        kvm: []const u8 = "kvm group",
        cow: []const u8 = "XFS reflink",
        linger: []const u8 = "on",
        command: ?[]const u8,
    };
    const cases = [_]Case{
        .{
            .output = prepared_server ++ "kvm_state=denied\nlinger_state=off\n" ++ check_end,
            .kvm = "/dev/kvm permission denied",
            .linger = "User linger off",
            .command = "ssh -t me@gpu-box 'sudo usermod -aG kvm $USER && sudo loginctl enable-linger $USER'",
        },
        .{
            .output = prepared_server ++ "kvm_state=missing\ncow_detail=Btrfs\n" ++ check_end,
            .kvm = "/dev/kvm not found: this server cannot run computers until virtualization is turned on for it",
            .cow = "Btrfs",
            .command = null,
        },
        // No command helps while there is none, whatever else is missing.
        .{
            .output = prepared_server ++ "kvm_state=missing\nlinger_state=off\n" ++ check_end,
            .kvm = "/dev/kvm not found: this server cannot run computers until virtualization is turned on for it",
            .linger = "User linger off",
            .command = null,
        },
        .{
            .output = prepared_server ++ "linger_state=off\n" ++ check_end,
            .linger = "User linger off",
            .command = "ssh -t me@gpu-box 'sudo loginctl enable-linger $USER'",
        },
        // No file is copied without blocks shared: nothing is installed until the store is made.
        .{
            .output = prepared_server ++ "cow_state=no\ncow_detail=ext4 (no reflink)\n" ++ check_end,
            .cow = "ext4 (no reflink); mount an XFS/Btrfs store or run linux-setup-xfs-store.sh init",
            .command = "ssh -t me@gpu-box 'sudo linux-setup-xfs-store.sh init \"$HOME/.local/share/ravine\" 64G'",
        },
    };
    var td = try testdir.make();
    defer td.remove();
    try testdir.runCasesParallel(cases.len, td.path(), struct {
        fn run(idx: usize, gpa: std.mem.Allocator, dir: [:0]const u8) !void {
            const case = cases[idx];
            var name_buf: [16]u8 = undefined;
            var res = try checkOf(gpa, dir, try std.fmt.bufPrint(&name_buf, "ssh-{d}", .{idx}), case.output);
            defer res.deinit(gpa);
            try testing.expectEqual(Outcome.root_needed, res.outcome);
            try testing.expectEqualStrings(case.kvm, res.kvm_detail);
            try testing.expectEqualStrings(case.cow, res.cow_detail);
            try testing.expectEqualStrings(case.linger, res.linger_detail);
            try testing.expectEqual(std.mem.eql(u8, case.kvm, "kvm group"), res.kvm_ok);
            try testing.expectEqual(!std.mem.startsWith(u8, case.cow, "ext4"), res.cow_ok);
            try testing.expectEqual(std.mem.eql(u8, case.linger, "on"), res.linger_ok);
            if (case.command) |want| try testing.expectEqualStrings(want, res.root_command.?) else try testing.expectEqual(null, res.root_command);
        }
    }.run);
}

test "checkServer: installed, older_installed, newer_installed, Darwin, and unreachable_host" {
    const Case = struct { output: []const u8, want: Outcome, platform: Platform = .linux, version: ?[]const u8 = null };
    const installed = "ravine_path=/home/me/.local/bin/ravine\nservice_active=yes\nlib_exists=yes\n";
    const mac = "os=Darwin\narch=arm64\ndistro=macOS 15.2\nkvm_state=na\ncow_state=na\ncow_detail=\nlinger_state=na\n";
    const cases = [_]Case{
        .{ .output = prepared_server ++ installed ++ "ravine_version=ravine 0.2.0, protocol 9\n" ++ check_end, .want = .installed, .version = "0.2.0" },
        .{ .output = prepared_server ++ installed ++ "ravine_version=ravine 0.1.4, protocol 8\n" ++ check_end, .want = .older_installed, .version = "0.1.4" },
        .{ .output = prepared_server ++ installed ++ "ravine_version=ravine 0.3.0, protocol 10\n" ++ check_end, .want = .newer_installed, .version = "0.3.0" },
        .{
            .output = prepared_server ++ mac ++ "ravine_path=/opt/homebrew/bin/ravine\nravine_version=ravine 0.2.0, protocol 9\n" ++ check_end,
            .want = .installed,
            .platform = .mac,
            .version = "0.2.0",
        },
        .{ .output = prepared_server ++ mac ++ check_end, .want = .unsupported_platform, .platform = .mac },
        // A block cut short is no answer.
        .{ .output = "RAVINE_CHECK_BEGIN\nos=Linux\narch=x86_64\n", .want = .unreachable_host, .platform = .other },
    };
    var td = try testdir.make();
    defer td.remove();
    try testdir.runCasesParallel(cases.len + 1, td.path(), struct {
        fn run(idx: usize, gpa: std.mem.Allocator, dir: [:0]const u8) !void {
            if (idx == cases.len) {
                // ssh reached no server: it exits with 255.
                var dead_buf: sys.PathBuf = undefined;
                var res = try checkServer(gpa, .{
                    .ssh_target = "me@offline",
                    .local_version = "0.2.0",
                    .local_protocol = 9,
                    .ssh_path = try remote.writeFakeSsh(dir, "dead", "exit 255", &dead_buf),
                });
                defer res.deinit(gpa);
                return testing.expectEqual(Outcome.unreachable_host, res.outcome);
            }
            const case = cases[idx];
            var name_buf: [16]u8 = undefined;
            var res = try checkOf(gpa, dir, try std.fmt.bufPrint(&name_buf, "ssh-{d}", .{idx}), case.output);
            defer res.deinit(gpa);
            try testing.expectEqual(case.want, res.outcome);
            try testing.expectEqual(case.platform, res.platform);
            try testing.expectEqualDeep(case.version, @as(?[]const u8, res.installed_version));
        }
    }.run);
}

/// A release in the directory `dir` of the home: a `ravine` that says `line` of itself and asks the
/// engine what else it is told, and an engine.
fn writeRelease(rig: *const Rig, dir: []const u8, line: []const u8) !void {
    try rig.write(dir, "ravine-engine", elf);
    var buf: [256]u8 = undefined;
    try rig.write(dir, "ravine", try std.fmt.bufPrint(&buf, "#!/bin/sh\nif [ \"$1\" != --version ]; then exec ask-engine; fi\necho '{s}'\n", .{line}));
    for ([_][]const u8{ "ravine", "ravine-engine" }) |name| {
        var path_buf: sys.PathBuf = undefined;
        try testing.expectEqual(@as(c_int, 0), c.chmod(try sys.pathZ(&path_buf, "{s}/{s}/{s}", .{ rig.home, dir, name }), 0o755));
    }
}

/// Has the service of `rig` start `commands`, `@` in each standing for the home; and be up or not.
fn serve(rig: *const Rig, active: bool, commands: []const []const u8) !void {
    var buf: [4096]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    for (commands) |command| {
        const program = command[0 .. std.mem.indexOfScalar(u8, command, ' ') orelse command.len];
        for ([_][]const u8{ "{ path=", program, " ; argv[]=", command, " ; ignore_errors=no ; start_time=[n/a] ; pid=7 }\n" }) |part| {
            var rest = std.mem.splitScalar(u8, part, '@');
            try w.writeAll(rest.first());
            while (rest.next()) |after| try w.print("{s}{s}", .{ rig.home, after });
        }
    }
    try testdir.writeFile(rig.td.path(), "exec-start", w.buffered());
    try rig.program("systemctl", "case \"$*\" in *ExecStart*) cat '{s}/exec-start' ;; *is-active*) exit {d} ;; esac\n", .{ rig.td.path(), @as(u8, if (active) 0 else 3) });
}

test "the engine a service starts tells its release" {
    const gpa = testing.allocator;
    var rig: Rig = undefined;
    try rig.make();
    defer rig.remove();
    try rig.program("uname", "if [ \"$1\" = -m ]; then echo x86_64; else echo Linux; fi\n", .{});
    try writeRelease(&rig, "opt", "ravine 0.3.0, protocol 9");
    try writeRelease(&rig, "usr", "ravine 0.1.4, protocol 9");
    try writeRelease(&rig, "old", "ravine 0.1.0, protocol 9");
    // A link leads to the engine: the `ravine` beside the link can be of another release.
    var path_buf: sys.PathBuf = undefined;
    try sys.unlink(try sys.pathZ(&path_buf, "{s}/usr/ravine-engine", .{rig.home}));
    var engine_buf: sys.PathBuf = undefined;
    try rig.link(try sys.pathZ(&engine_buf, "{s}/opt/ravine-engine", .{rig.home}), "usr/ravine-engine");
    for ([_][]const u8{
        "@/opt/ravine-engine --driver helper --helper @/old/ravine-helper",
        "@/usr/nice -n 5 @/opt/ravine-engine --data /d",
        "@/usr/env A=@/old/ravine-engine @/opt/ravine-engine",
        "@/usr/systemd-run --scope @/opt/ravine-engine",
        "@/usr/systemd-run --user -p MemoryMax=2G --unit x --nice=5 -- @/opt/ravine-engine --data /d",
        "@/usr/sudo -n -u me A=1 @/opt/ravine-engine",
        "@/usr/sudo -u me nice -n 5 @/opt/ravine-engine",
        "@/usr/sh -c exec @/opt/ravine-engine --data $HOME/d",
        "@/usr/sh -c exec nice @/opt/ravine-engine",
        "@/usr/ravine-engine --data /d",
    }) |command| {
        errdefer std.debug.print("started by: {s}\n", .{command});
        try serve(&rig, true, &.{command});
        var res = try rig.check(gpa);
        defer res.deinit(gpa);
        try testing.expect(res.tells_running_engine);
        try testing.expectEqual(Outcome.newer_installed, res.outcome);
        try testing.expectEqualStrings("0.3.0", res.installed_version.?);
        try testing.expect(std.mem.endsWith(u8, res.installed_ravine_path.?, "/home/opt/ravine"));
    }

    try writeRelease(&rig, "script", "ravine 0.1.4, protocol 9");
    try rig.write("script", "ravine-engine", "#!/bin/sh\n");
    for ([_][]const []const u8{
        &.{"@/script/ravine-engine"},
        &.{"@/usr/podman run --rm ravine:0.3 @/old/ravine-engine"},
        &.{"@/usr/start --fallback @/old/ravine-engine"},
        &.{"@/usr/sh -c [ -x @/old/ravine-engine ] && exec @/opt/run"},
        &.{"@/usr/sh -c exec @/opt/run --fallback @/old/ravine-engine"},
        &.{"@/usr/sh -c @/old/ravine-engine"},
        &.{"@/usr/sh -c exec @/old/ravine-engine ; exec @/opt/run"},
        &.{"@/usr/nice -5 start @/old/ravine-engine"},
        &.{"@/usr/env start @/old/ravine-engine"},
        &.{"@/usr/systemd-run -M box @/old/ravine-engine"},
        &.{"@/usr/systemd-run --user -Mbox @/old/ravine-engine"},
        &.{"@/usr/systemd-run -Hbox @/old/ravine-engine"},
        &.{"@/usr/sudo -R /srv @/old/ravine-engine"},
        &.{"@/usr/sudo -hbox @/old/ravine-engine"},
        &.{"@/usr/sudo -R/srv @/old/ravine-engine"},
        &.{"@/usr/systemd-run -p RootDirectory=/srv @/old/ravine-engine"},
        &.{"@/usr/systemd-run -pRootImage=/srv.raw @/old/ravine-engine"},
        &.{"@/usr/systemd-run --property=RootDirectory=/srv @/old/ravine-engine"},
        &.{"@/usr/systemd-run --property RootImage=/srv.raw @/old/ravine-engine"},
        &.{"@/usr/start-ravine"},
        &.{"@/usr/nice -n 5 ravine-engine"},
        &.{"@/usr/sh -c @/opt/run"},
        &.{},
        &.{"@/usr/sh -c @/opt/ravine-engine || @/old/ravine-engine"},
        &.{ "@/opt/ravine-engine", "@/old/ravine-engine" },
    }) |commands| {
        errdefer std.debug.print("started by: {s}\n", .{if (commands.len > 0) commands[0] else "nothing"});
        try serve(&rig, true, commands);
        var res = try rig.check(gpa);
        defer res.deinit(gpa);
        try testing.expect(!res.tells_running_engine and res.service_active);
        try testing.expectEqual(null, res.installed_version);
    }
}

test "a server's release is the one its service starts, and it is newer as soon as one of its two is" {
    const older = "ravine 0.1.4, protocol 8";
    const same = "ravine 0.2.0, protocol 9";
    const newer = "ravine 0.3.0, protocol 10";
    const Row = struct {
        found: []const u8 = "",
        served: []const u8,
        active: []const u8 = "yes",
        linger: []const u8 = "on",
        outcome: Outcome,
        version: ?[]const u8,
        tells: bool = true,
        relation: ?VersionRelation,
        unknown: bool = false,
    };
    var td = try testdir.make();
    defer td.remove();
    for ([_]Row{
        .{ .found = older, .served = newer, .outcome = .newer_installed, .version = "0.3.0", .relation = .newer },
        .{ .found = older, .served = "ravine 0.10.0, protocol 9", .outcome = .newer_installed, .version = "0.10.0", .relation = .newer },
        .{ .found = older, .served = same, .outcome = .installed, .version = "0.2.0", .relation = .same },
        .{ .found = older, .served = "ravine 0.2.0-beta.2, protocol 9", .outcome = .older_installed, .version = "0.2.0-beta.2", .relation = .older },
        .{ .found = older, .served = older, .outcome = .older_installed, .version = "0.1.4", .relation = .older },
        // A service whose `ravine` is not in the path is seen all the same, running or not.
        .{ .served = newer, .outcome = .newer_installed, .version = "0.3.0", .relation = .newer },
        .{ .served = same, .outcome = .installed, .version = "0.2.0", .relation = .same },
        .{ .served = older, .outcome = .older_installed, .version = "0.1.4", .relation = .older },
        .{ .served = newer, .active = "no", .outcome = .newer_installed, .version = "0.3.0", .relation = .newer },
        .{ .served = same, .active = "no", .outcome = .installed, .version = "0.2.0", .relation = .same },
        .{ .served = older, .active = "no", .outcome = .older_installed, .version = "0.1.4", .relation = .older },
        .{ .served = "", .active = "no", .outcome = .ready, .version = null, .tells = false, .relation = null },
        // A release that cannot be read is an engine nobody knows, and not none.
        .{ .served = "gibberish", .active = "no", .outcome = .ready, .version = null, .tells = false, .relation = null, .unknown = true },
        .{ .found = older, .served = "ravine 1.x, protocol 9", .active = "no", .outcome = .older_installed, .version = "0.1.4", .tells = false, .relation = null, .unknown = true },
        .{ .served = "ravine 99.0.0+build.2, protocol 9", .active = "no", .outcome = .newer_installed, .version = "99.0.0+build.2", .relation = .newer },
        .{ .served = "ravine 0.2.0+build.2, protocol 9", .outcome = .installed, .version = "0.2.0+build.2", .relation = .same },
        // The release in the path is replaced as well: neither is ever set back.
        .{ .found = newer, .served = older, .outcome = .newer_installed, .version = "0.3.0", .relation = .newer },
        .{ .found = same, .served = older, .outcome = .older_installed, .version = "0.1.4", .relation = .older },
        .{ .found = same, .served = older, .linger = "off", .outcome = .root_needed, .version = "0.1.4", .relation = .older },
        // A service that runs and tells no release.
        .{ .found = older, .served = "", .outcome = .older_installed, .version = "0.1.4", .tells = false, .relation = null, .unknown = true },
        .{ .found = older, .served = "ravine $(evil), protocol 9", .outcome = .older_installed, .version = "0.1.4", .tells = false, .relation = null, .unknown = true },
        .{ .found = older, .served = "ravine gibberish", .outcome = .older_installed, .version = "0.1.4", .tells = false, .relation = null, .unknown = true },
        .{ .found = newer, .served = "", .outcome = .newer_installed, .version = "0.3.0", .tells = false, .relation = .newer },
        .{ .served = "", .outcome = .ready, .version = null, .tells = false, .relation = null, .unknown = true },
    }) |row| {
        errdefer std.debug.print("found: {s}; served: {s}; active: {s}\n", .{ row.found, row.served, row.active });
        var buf: [1024]u8 = undefined;
        const output = try std.fmt.bufPrint(&buf, "{s}service_active={s}\nlinger_state={s}\nravine_version={s}\nserved_version={s}\n{s}", .{ prepared_server, row.active, row.linger, row.found, row.served, check_end });
        var res = try checkOf(testing.allocator, td.path(), "ssh", output);
        defer res.deinit(testing.allocator);
        try testing.expectEqual(row.outcome, res.outcome);
        if (row.version) |version| try testing.expectEqualStrings(version, res.installed_version.?) else try testing.expectEqual(null, res.installed_version);
        try testing.expectEqual(row.tells, res.tells_running_engine);
        try testing.expectEqual(row.relation, res.relation);
        try testing.expectEqual(row.unknown, res.engine_unknown);
        // An older engine that needs root first comes with the command.
        if (row.outcome == .root_needed) try testing.expect(std.mem.indexOf(u8, res.root_command.?, "loginctl enable-linger") != null);
    }
}

test "checkServer executes real POSIX check_script locally without writing any files" {
    const gpa = testing.allocator;
    var rig: Rig = undefined;
    try rig.make();
    defer rig.remove();
    var res = try checkServer(gpa, .{ .ssh_target = "me@localcheck", .local_version = "0.2.0", .local_protocol = 9, .ssh_path = rig.ssh });
    defer res.deinit(gpa);

    try testing.expect(res.outcome != .unreachable_host);
    try testing.expectEqualStrings(rig.home, res.home_dir);
    try testing.expect(res.os_name.len > 0);
    try testing.expect(res.arch.len > 0);

    // Strictly read-only: nothing was made in the home.
    const entries = try sys.listDir(gpa, rig.home);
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

/// The programs that write down in `audit.log` what is hashed and what is made to run, in order.
fn auditHashAndChmod(rig: *const Rig) !void {
    const dir = rig.td.path();
    try rig.program("chmod", "echo \"CHMOD $*\" >> '{s}/audit.log'\nif [ -x /bin/chmod ]; then exec /bin/chmod \"$@\"; else exec /usr/bin/chmod \"$@\"; fi\n", .{dir});
    try rig.program("sha256sum",
        \\echo "HASH $*" >> '{s}/audit.log'
        \\for sum in /usr/bin/sha256sum /sbin/sha256sum; do
        \\  if [ -x "$sum" ]; then exec "$sum" "$@"; fi
        \\done
        \\exec /usr/bin/shasum -a 256 "$@"
        \\
    , .{dir});
}

test "installServer: verified push transfers all 6 files, checks SHA-256 before chmod +x, writes 3 fixed paths, restarts service, and updates in place" {
    const gpa = testing.allocator;
    var rig: Rig = undefined;
    try rig.make();
    defer rig.remove();
    try auditHashAndChmod(&rig);

    var progress: ProgressLog = .{};
    var res = try installServer(gpa, .{
        .ssh_target = "me@gpu-box",
        .version = "0.2.0",
        .local_protocol = 9,
        .bundle_dir = rig.bundle,
        .ssh_path = rig.ssh,
        .progress_fn = ProgressLog.callback,
        .progress_ctx = &progress,
    });
    defer res.deinit(gpa);

    try testing.expectEqual(InstallOutcome.ok, res.outcome);
    try rig.expectPath(bin_path, res.remote_ravine_path.?);
    try rig.expectPath(data_path, res.remote_data_dir.?);

    // Progress was said of all 3 phases, to the end of each.
    try testing.expect(progress.saw_programs);
    try testing.expect(progress.saw_runtime);
    try testing.expect(progress.saw_service);
    try testing.expectEqual(progress.programs_total, progress.programs_done);
    try testing.expectEqual(progress.runtime_total, progress.runtime_done);
    try testing.expectEqual(@as(u64, 1), progress.service_done);

    // All 6 files are there, with their exact modes and contents.
    for (payload_files) |pf| {
        var name_buf: [64]u8 = undefined;
        const at = try std.fmt.bufPrint(&name_buf, lib_path ++ "/0.2.0/{s}", .{pf.name});
        var path_buf: sys.PathBuf = undefined;
        const st = try sys.stat(try sys.pathZ(&path_buf, "{s}/{s}", .{ rig.home, at }));
        try testing.expectEqual(sys.Info.Kind.file, st.kind);
        try testing.expectEqual(@as(u32, if (pf.executable) 0o755 else 0o644), st.mode & 0o777);
        const src = try sys.readFileAlloc(gpa, try sys.pathZ(&path_buf, "{s}/{s}", .{ rig.bundle, pf.name }), 4096);
        defer gpa.free(src);
        try rig.expectFile(at, src);
    }
    var link_buf: [sys.path_max]u8 = undefined;
    try rig.expectPath(lib_path ++ "/0.2.0/ravine", try rig.linkAt(bin_path, &link_buf));

    // The systemd unit holds the directives the engine needs.
    var unit_buf: sys.PathBuf = undefined;
    const unit_file = try sys.pathZ(&unit_buf, "{s}/{s}", .{ rig.home, unit_path });
    const unit_text = try sys.readFileAlloc(gpa, unit_file, 8192);
    defer gpa.free(unit_text);
    for ([_][]const u8{
        "Type=exec",                                "--systemd-scope",
        "KillMode=process",                         "NoNewPrivileges=yes",
        "UMask=0077",                               "LimitCORE=0",
        "%h/.local/lib/ravine/0.2.0/ravine-engine", "--base-disk %h/.local/share/ravine/base/disk.raw",
    }) |want| try testing.expect(std.mem.indexOf(u8, unit_text, want) != null);

    // Every one of the 6 files was hashed before the first was made to run.
    const audit = try rig.log("audit.log");
    defer gpa.free(audit);
    const first_chmod = std.mem.indexOf(u8, audit, "CHMOD ") orelse return error.TestUnexpectedResult;
    try testing.expectEqual(@as(usize, 6), std.mem.count(u8, audit[0..first_chmod], "HASH "));
    try testing.expectEqual(@as(usize, 6), std.mem.count(u8, audit, "HASH "));

    const systemctl = try rig.log("systemctl.log");
    defer gpa.free(systemctl);
    for ([_][]const u8{
        "--user daemon-reload",
        "--user enable ravine-engine.service",
        "--user restart ravine-engine.service",
        "--user is-active --quiet ravine-engine.service",
    }) |want| try testing.expect(std.mem.indexOf(u8, systemctl, want) != null);
    try testing.expectError(error.NotFound, rig.log("sudo.ran"));

    // In-place update to 0.3.0 with custom remote_data_dir: leaves 0.2.0 intact while updating link + unit.
    try rig.bundleOf("0.3.0");
    var up = try installServer(gpa, .{
        .ssh_target = "me@gpu-box",
        .remote_data_dir = "/srv/ravine",
        .version = "0.3.0",
        .local_protocol = 9,
        .bundle_dir = rig.bundle,
        .ssh_path = rig.ssh,
    });
    defer up.deinit(gpa);
    try testing.expectEqual(InstallOutcome.ok, up.outcome);
    try testing.expectEqualStrings("/srv/ravine", up.remote_data_dir.?);
    var old_dir_buf: sys.PathBuf = undefined;
    _ = try sys.stat(try sys.pathZ(&old_dir_buf, "{s}/{s}/0.2.0/ravine-helper", .{ rig.home, lib_path }));
    const updated_unit = try sys.readFileAlloc(gpa, unit_file, 8192);
    defer gpa.free(updated_unit);
    for ([_][]const u8{ "--data /srv/ravine", "--base-disk /srv/ravine/base/disk.raw", "%h/.local/lib/ravine/0.3.0/ravine-engine" }) |want| {
        try testing.expect(std.mem.indexOf(u8, updated_unit, want) != null);
    }
}

test "an install never sets a server back, whichever tells its release" {
    const gpa = testing.allocator;
    for ([_]struct { tells: enum { runs, stopped, in_path }, version: []const u8, replace_same: bool }{
        .{ .tells = .runs, .version = "0.3.0", .replace_same = false },
        .{ .tells = .runs, .version = "0.3.0", .replace_same = true },
        .{ .tells = .stopped, .version = "0.3.0", .replace_same = false },
        .{ .tells = .stopped, .version = "0.3.0", .replace_same = true },
        .{ .tells = .in_path, .version = "0.3.0", .replace_same = false },
        .{ .tells = .in_path, .version = "0.3.0", .replace_same = true },
        // Versions no install of this Mac's would name a directory by, or that are past 32 bits.
        .{ .tells = .stopped, .version = "99.0.0+build.2", .replace_same = false },
        .{ .tells = .in_path, .version = "0.3.0-rc.1+build.2", .replace_same = false },
        .{ .tells = .stopped, .version = "0.2.20261222105359", .replace_same = false },
    }) |row| {
        errdefer std.debug.print("{s} {t}\n", .{ row.version, row.tells });
        var rig: Rig = undefined;
        try rig.make();
        defer rig.remove();
        switch (row.tells) {
            .runs => try rig.serveRelease(row.version, false),
            .stopped => try rig.serveRelease(row.version, true),
            // The service starts an older one than the first `ravine` in the path.
            .in_path => {
                try rig.serveRelease("0.1.4", false);
                var line_buf: [256]u8 = undefined;
                try writeRelease(&rig, lib_path ++ "/in-path", try std.fmt.bufPrint(&line_buf, "ravine {s}, protocol 9", .{row.version}));
                try rig.mkdirs(".local/bin");
                try rig.shell("ln -s \"$HOME/" ++ lib_path ++ "/in-path/ravine\" \"$HOME/" ++ bin_path ++ "\"", .{});
            },
        }
        try rig.shell("cat \"$HOME/{s}\" > \"$HOME/unit-before\"; rm -f '{s}/systemctl.log'", .{ unit_path, rig.td.path() });
        try rig.program("tar", "echo sent >> '{s}/tar.log'\nexit 1\n", .{rig.td.path()});
        var res = if (row.replace_same) try rig.reinstall(gpa) else try rig.install(gpa);
        defer res.deinit(gpa);
        try testing.expectEqual(InstallOutcome.failed, res.outcome);
        try testing.expectEqual(Reason.newer_installed, res.reason.?);
        try testing.expectEqualStrings(row.version, res.found_version.?);
        var said_buf: [256]u8 = undefined;
        try testing.expectEqualStrings(try std.fmt.bufPrint(&said_buf, "the server runs a newer Ravine ({s}) than this machine (0.2.0): update Ravine on this Mac. Servers are never downgraded.", .{row.version}), res.detail.?);
        // Nothing was sent, and nothing changed.
        try testing.expectError(error.NotFound, rig.log("tar.log"));
        try rig.expectNone(lib_path ++ "/0.2.0");
        try rig.shell("cmp \"$HOME/{s}\" \"$HOME/unit-before\"; [ -z \"$(ls -A \"$HOME/{s}\" | grep '^[.]')\" ] || exit 1", .{ unit_path, lib_path });
        const systemctl = try rig.log("systemctl.log");
        defer gpa.free(systemctl);
        for ([_][]const u8{ "daemon-reload", "enable", "restart" }) |word| try testing.expect(std.mem.indexOf(u8, systemctl, word) == null);
    }
}

test "an install changes nothing where a service's release cannot be read, though it is stopped" {
    const gpa = testing.allocator;
    // One that says nothing at all is what an install that failed can leave: it is replaced.
    for ([_]struct { line: []const u8, stopped: bool, says: ?[]const u8 }{
        .{ .line = "ravine 1.x, protocol 9", .stopped = false, .says = "ravine-engine.service runs on this server, and which release it starts could not be read, so nothing was installed. If it is older than 0.2.0, stop it there with systemctl --user stop ravine-engine.service, then run this again." },
        .{ .line = "ravine 1.x, protocol 9", .stopped = true, .says = "Which release ravine-engine.service starts on this server could not be read, so nothing was installed. If it is older than 0.2.0, remove ~/.config/systemd/user/ravine-engine.service there, then run this again. The computers and their data are kept." },
        .{ .line = "", .stopped = true, .says = null },
    }) |row| {
        errdefer std.debug.print("says: {s}; stopped: {}\n", .{ row.line, row.stopped });
        var rig: Rig = undefined;
        try rig.make();
        defer rig.remove();
        try rig.program("uname", "if [ \"$1\" = -m ]; then echo x86_64; else echo Linux; fi\n", .{});
        try rig.serveRelease("0.1.4", true);
        try writeRelease(&rig, lib_path ++ "/0.1.4", row.line);
        if (!row.stopped) try rig.shell("systemctl --user restart ravine-engine.service", .{});
        const unit = try readHome(&rig, unit_path);
        defer gpa.free(unit);
        var check = try rig.check(gpa);
        defer check.deinit(gpa);
        try testing.expect(!check.tells_running_engine);
        var res = try rig.install(gpa);
        defer res.deinit(gpa);
        const says = row.says orelse {
            try testing.expectEqual(InstallOutcome.ok, res.outcome);
            continue;
        };
        try testing.expectEqual(Reason.engine_unknown, res.reason.?);
        try testing.expectEqualStrings(says, res.detail.?);
        try rig.expectFile(unit_path, unit);
    }
}

test "an install another Mac overtook while its files were sent changes nothing" {
    const gpa = testing.allocator;
    for ([_]struct { put: []const u8, outcome: InstallOutcome, reason: ?Reason }{
        .{ .put = "0.3.0", .outcome = .failed, .reason = .newer_installed },
        .{ .put = "0.2.0", .outcome = .ok, .reason = null },
        .{ .put = "0.1.9", .outcome = .failed, .reason = .changed_meanwhile },
    }) |row| {
        errdefer std.debug.print("put there meanwhile: {s}\n", .{row.put});
        var rig: Rig = undefined;
        try rig.make();
        defer rig.remove();
        try rig.serveRelease(row.put, false);
        try rig.serveRelease("0.1.4", false);
        var unit_buf: [256]u8 = undefined;
        const unit = try std.fmt.bufPrint(&unit_buf, Rig.unit_of, .{row.put});
        try rig.overtake(unit);
        var res = try rig.install(gpa);
        defer res.deinit(gpa);
        try testing.expectEqual(row.outcome, res.outcome);
        try testing.expectEqual(row.reason, res.reason);
        if (row.reason == .changed_meanwhile) try testing.expectEqualStrings("Another Mac changed Ravine on this server while the files were sent, so nothing was installed. Run this again.", res.detail.?);
        try rig.expectFile(unit_path, unit);
        const systemctl = try rig.log("systemctl.log");
        defer gpa.free(systemctl);
        try testing.expect(std.mem.indexOf(u8, systemctl, "restart") == null);
    }
}

test "an install is done only with the data directory it was asked for" {
    const gpa = testing.allocator;
    // The release the service starts and its directory of the home: at first, and as another Mac left it
    // while the files were sent. This install asks for `asked`.
    for ([_]struct { version: []const u8, data: []const u8, then: ?[]const u8 = null, update: bool = false, reason: ?Reason = null, ours: bool }{
        .{ .version = "0.2.0", .data = "asked", .ours = false },
        .{ .version = "0.2.0", .data = "other", .ours = true },
        .{ .version = "0.1.4", .data = "other", .ours = true },
        .{ .version = "0.1.4", .data = "asked", .then = "asked", .ours = false },
        .{ .version = "0.1.4", .data = "asked", .then = "other", .reason = .changed_meanwhile, .ours = false },
        // The same release put there again, as asked, also when another Mac put it there first.
        .{ .version = "0.1.4", .data = "asked", .then = "asked", .update = true, .ours = true },
        .{ .version = "0.1.4", .data = "asked", .then = "other", .update = true, .reason = .changed_meanwhile, .ours = false },
    }) |row| {
        errdefer std.debug.print("has {s} in {s}, then {?s}, an update: {}\n", .{ row.version, row.data, row.then, row.update });
        var rig: Rig = undefined;
        try rig.make();
        defer rig.remove();
        for ([_][]const u8{ "asked", "other" }) |dir| try rig.mkdirs(dir);
        const unit_in = "[Service]\nExecStart=%h/" ++ lib_path ++ "/{s}/ravine-engine --driver helper --data {s}/{s}\n";
        try rig.serveRelease("0.2.0", true);
        try rig.serveRelease(row.version, true);
        var unit_buf: [512]u8 = undefined;
        var theirs = try std.fmt.bufPrint(&unit_buf, unit_in, .{ row.version, rig.home, row.data });
        try rig.write(".config/systemd/user", "ravine-engine.service", theirs);
        try rig.shell("systemctl --user daemon-reload; systemctl --user restart ravine-engine.service; rm '{s}/systemctl.log'", .{rig.td.path()});
        if (row.then) |data| {
            theirs = try std.fmt.bufPrint(&unit_buf, unit_in, .{ "0.2.0", rig.home, data });
            try rig.overtake(theirs);
        }
        var asked_buf: sys.PathBuf = undefined;
        const asked = try sys.pathZ(&asked_buf, "{s}/asked", .{rig.home});
        var res = try installServer(gpa, .{ .ssh_target = "me@gpu-box", .remote_data_dir = asked, .version = "0.2.0", .local_protocol = 9, .bundle_dir = rig.bundle, .ssh_path = rig.ssh, .replace_same = row.update });
        defer res.deinit(gpa);
        try testing.expectEqual(row.reason, res.reason);
        try testing.expectEqual(if (row.reason == null) InstallOutcome.ok else .failed, res.outcome);
        if (row.reason == null) try testing.expectEqualStrings(asked, res.remote_data_dir.?);
        const unit = try readHome(&rig, unit_path);
        defer gpa.free(unit);
        const systemctl = try rig.log("systemctl.log");
        defer gpa.free(systemctl);
        try testing.expectEqual(row.ours, std.mem.indexOf(u8, systemctl, "restart") != null);
        if (!row.ours) {
            try testing.expectEqualStrings(theirs, unit);
            continue;
        }
        var data_buf: [512]u8 = undefined;
        try testing.expect(std.mem.indexOf(u8, unit, try std.fmt.bufPrint(&data_buf, "--data {s} ", .{asked})) != null);
        var named_buf: [64]u8 = undefined;
        var dir_buf: [128]u8 = undefined;
        try rig.expectBundled(try std.fmt.bufPrint(&dir_buf, lib_path ++ "/{s}", .{try unitNames(&rig, &named_buf)}));
    }
}

test "an install that is given no data directory keeps the one the service has" {
    // `@` stands for the home. An update names the directory the server was registered with, which another
    // Mac may have changed since.
    const Row = struct { version: []const u8 = "0.1.4", unit: []const u8, stopped: bool = false, gone: bool = false, update: ?[]const u8 = null, keeps: []const u8, ours: bool = true };
    const rows = [_]Row{
        .{ .unit = "--data @/srv --helper x", .keeps = "@/srv" },
        .{ .unit = "--driver helper --data @/srv", .keeps = "@/srv" },
        .{ .unit = "--data @/srv", .stopped = true, .keeps = "@/srv" },
        // Its files are gone: the computers are where its unit says.
        .{ .unit = "--data @/srv", .stopped = true, .gone = true, .keeps = "@/srv" },
        .{ .unit = "--driver helper\nEnvironment=RAVINE_DATA=@/srv LANG=C", .keeps = "@/srv" },
        .{ .unit = "--driver helper\nEnvironment=\"RAVINE_DATA=@/srv\" LANG=C", .keeps = "@/srv" },
        .{ .version = "0.2.0", .unit = "--data @/srv", .keeps = "@/srv", .ours = false },
        .{ .version = "0.2.0", .unit = "--data @/srv", .stopped = true, .keeps = "@/srv" },
        .{ .unit = "--data @/srv", .update = "@/registered", .keeps = "@/srv" },
        .{ .unit = "--driver helper", .update = "@/registered", .keeps = "@/" ++ data_path },
        .{ .unit = "--driver helper", .keeps = "@/" ++ data_path },
    };
    try testdir.runCasesParallel(rows.len, {}, struct {
        fn run(idx: usize, gpa: std.mem.Allocator, _: void) !void {
            const row = rows[idx];
            errdefer std.debug.print("has {s} by {s}, stopped: {}, an update: {?s}\n", .{ row.version, row.unit, row.stopped, row.update });
            var rig: Rig = undefined;
            try rig.make();
            defer rig.remove();
            try rig.program("uname", "if [ \"$1\" = -m ]; then echo x86_64; else echo Linux; fi\n", .{});
            for ([_][]const u8{ "srv", "registered" }) |dir| try rig.mkdirs(dir);
            var unit_buf: [1024]u8 = undefined;
            const unit = try serveIn(&rig, &unit_buf, row.version, row.unit, row.stopped);
            if (row.gone) try rig.shell("rm -r \"$HOME/" ++ lib_path ++ "\"", .{});
            var keeps_buf: [sys.path_max]u8 = undefined;
            const keeps = try atHome(&keeps_buf, &rig, row.keeps);
            var asked_buf: [sys.path_max]u8 = undefined;
            const asked = try atHome(&asked_buf, &rig, row.update orelse "@/registered");
            const is_default = std.mem.endsWith(u8, row.keeps, data_path);

            // The check says the same of it, and what another one asked for would leave behind.
            for ([_]?[]const u8{ null, asked }) |dir| {
                var check = try checkServer(gpa, .{ .ssh_target = "me@gpu-box", .remote_data_dir = dir, .local_version = "0.2.0", .local_protocol = 9, .ssh_path = rig.ssh });
                defer check.deinit(gpa);
                try testing.expectEqualStrings(dir orelse keeps, check.data_dir);
                try testing.expectEqual(dir == null, check.serves_data_dir);
                if (dir != null) try testing.expectEqualStrings(keeps, check.left_data_dir.?) else try testing.expectEqual(null, check.left_data_dir);
                if (dir == null and !is_default) try testing.expectEqualStrings(keeps, check.kept_data_dir.?) else try testing.expectEqual(null, check.kept_data_dir);
            }

            var res = try installServer(gpa, .{
                .ssh_target = "me@gpu-box",
                .remote_data_dir = if (row.update != null) asked else null,
                .keeps_data = row.update != null,
                .version = "0.2.0",
                .local_protocol = 9,
                .bundle_dir = rig.bundle,
                .ssh_path = rig.ssh,
            });
            defer res.deinit(gpa);
            try testing.expectEqual(null, res.reason);
            try testing.expectEqual(InstallOutcome.ok, res.outcome);
            try testing.expectEqualStrings(keeps, res.remote_data_dir.?);
            try testing.expectEqualStrings(if (is_default) "" else keeps, res.kept_data_dir.?);
            const systemctl = try rig.log("systemctl.log");
            defer testing.allocator.free(systemctl);
            try testing.expectEqual(row.ours, std.mem.indexOf(u8, systemctl, "restart") != null);
            const now = try readHome(&rig, unit_path);
            defer testing.allocator.free(now);
            if (!row.ours) return testing.expectEqualStrings(unit, now);
            var line_buf: [1024]u8 = undefined;
            const names = std.mem.indexOf(u8, now, try std.fmt.bufPrint(&line_buf, " --data {s} ", .{keeps})) != null;
            try testing.expectEqual(!is_default, names);
            try testing.expectEqual(!is_default, std.mem.indexOf(u8, now, "--data ") != null);
            const base = try std.fmt.bufPrint(&line_buf, "--base-disk {s}/base/disk.raw\n", .{if (is_default) "%h/" ++ data_path else keeps});
            try testing.expect(std.mem.indexOf(u8, now, base) != null);
        }
    }.run);
}

test "a data directory of the service that no command can be given is told, and nothing is installed" {
    const gpa = testing.allocator;
    for ([_]struct { version: []const u8, unit: []const u8, dir: []const u8 }{
        .{ .version = "0.1.4", .unit = "--data @/my data --helper x", .dir = "@/my data" },
        // This very release is not said to be there: it could not be reached.
        .{ .version = "0.2.0", .unit = "--driver helper\nEnvironment=\"RAVINE_DATA=@/my data\" LANG=C", .dir = "@/my data" },
    }) |row| {
        errdefer std.debug.print("has {s} by {s}\n", .{ row.version, row.unit });
        var rig: Rig = undefined;
        try rig.make();
        defer rig.remove();
        try rig.program("uname", "if [ \"$1\" = -m ]; then echo x86_64; else echo Linux; fi\n", .{});
        var unit_buf: [1024]u8 = undefined;
        const unit = try serveIn(&rig, &unit_buf, row.version, row.unit, false);
        var check = try rig.check(gpa);
        defer check.deinit(gpa);
        try testing.expect(!check.serves_data_dir and check.kept_data_dir == null);
        var res = try rig.install(gpa);
        defer res.deinit(gpa);
        try testing.expectEqual(InstallOutcome.failed, res.outcome);
        try testing.expectEqual(Reason.engine_unknown, res.reason.?);
        try testing.expectEqualStrings(check.refusal.?, res.detail.?);
        var dir_buf: [sys.path_max]u8 = undefined;
        try testing.expect(std.mem.indexOf(u8, res.detail.?, try atHome(&dir_buf, &rig, row.dir)) != null);
        try rig.expectFile(unit_path, unit);
        const systemctl = try rig.log("systemctl.log");
        defer gpa.free(systemctl);
        try testing.expect(std.mem.indexOf(u8, systemctl, "restart") == null);

        // Another one that is asked for takes its place.
        var asked_buf: [sys.path_max]u8 = undefined;
        const asked = try atHome(&asked_buf, &rig, "@/asked");
        var moved = try installServer(gpa, .{ .ssh_target = "me@gpu-box", .remote_data_dir = asked, .version = "0.2.0", .local_protocol = 9, .bundle_dir = rig.bundle, .ssh_path = rig.ssh });
        defer moved.deinit(gpa);
        try testing.expectEqual(InstallOutcome.ok, moved.outcome);
        try testing.expectEqualStrings(asked, moved.remote_data_dir.?);
        try testing.expectEqual(null, moved.kept_data_dir);
    }
}

/// Has the service of `rig` be an install's of the release `version`, whose engine is started with `words`,
/// and returns its unit, in `buf`. Nothing is in the log of systemctl then.
fn serveIn(rig: *const Rig, buf: []u8, version: []const u8, words: []const u8, stopped: bool) ![]const u8 {
    try rig.serveRelease(version, true);
    var unit: std.Io.Writer = .fixed(buf);
    try unit.print("[Service]\nExecStart=%h/" ++ lib_path ++ "/{s}/ravine-engine ", .{version});
    try writeAt(&unit, rig.home, words);
    try unit.writeAll("\n");
    try rig.write(".config/systemd/user", "ravine-engine.service", unit.buffered());
    try rig.shell("systemctl --user daemon-reload; if ! {}; then systemctl --user restart ravine-engine.service; fi; rm '{s}/systemctl.log'", .{ stopped, rig.td.path() });
    return unit.buffered();
}

/// `text`, in `buf`, with the home of `rig` for each `@`.
fn atHome(buf: []u8, rig: *const Rig, text: []const u8) ![]const u8 {
    var w: std.Io.Writer = .fixed(buf);
    try writeAt(&w, rig.home, text);
    return w.buffered();
}

/// Writes `text`, with `home` for each `@`.
fn writeAt(w: *std.Io.Writer, home: []const u8, text: []const u8) !void {
    var rest = std.mem.splitScalar(u8, text, '@');
    try w.writeAll(rest.first());
    while (rest.next()) |after| try w.print("{s}{s}", .{ home, after });
}

test "a server that has the release already is reached by the `ravine` of the engine that runs" {
    const gpa = testing.allocator;
    for ([_]bool{ false, true }) |linked| {
        var rig: Rig = undefined;
        try rig.make();
        defer rig.remove();
        // An older one is ahead in the path.
        try rig.program("ravine", "if [ \"$1\" != --version ]; then exit 1; fi\necho 'ravine 0.1.4, protocol 9'\n", .{});
        try rig.program("uname", "if [ \"$1\" = -m ]; then echo x86_64; else echo Linux; fi\n", .{});
        try rig.serveRelease("0.2.0", false);
        if (linked) {
            try rig.mkdirs(".local/bin");
            try rig.shell("ln -s \"$HOME/" ++ lib_path ++ "/0.2.0/ravine\" \"$HOME/" ++ bin_path ++ "\"", .{});
        }
        // The link is what an update keeps leading to the one that runs.
        const want = if (linked) "/home/" ++ bin_path else "/home/" ++ lib_path ++ "/0.2.0/ravine";
        var res = try rig.install(gpa);
        defer res.deinit(gpa);
        try testing.expectEqual(InstallOutcome.ok, res.outcome);
        try testing.expect(std.mem.endsWith(u8, res.remote_ravine_path.?, want));
        var check = try rig.check(gpa);
        defer check.deinit(gpa);
        try testing.expectEqual(VersionRelation.same, check.relation.?);
        try testing.expect(std.mem.endsWith(u8, check.installed_ravine_path.?, want));
    }
}

test "an install refuses before it changes anything" {
    const gpa = testing.allocator;
    for ([_]struct { without: enum { flock, lock, systemd, release, program }, reason: Reason, says: []const u8 }{
        .{ .without = .flock, .reason = .no_flock, .says = "The program flock, of the package util-linux, is missing on this server or does not work" },
        .{ .without = .lock, .reason = .busy, .says = "Another install or uninstall is still finishing on this server. Nothing was changed. Try again in a few minutes." },
        .{ .without = .systemd, .reason = .no_systemd, .says = "The systemd of this user (systemctl --user) does not answer on this server" },
        .{ .without = .release, .reason = .wrong_files, .says = "The files sent are those of Ravine 0.1.0, not 0.2.0. Nothing was installed." },
        .{ .without = .program, .reason = .wrong_files, .says = "The ravine that was sent does not run on this server. Nothing was installed." },
    }) |row| {
        errdefer std.debug.print("without: {t}\n", .{row.without});
        var rig: Rig = undefined;
        try rig.make();
        defer rig.remove();
        switch (row.without) {
            // A Linux has its own, so there it is one that does not work.
            .flock => if (sys.is_darwin) {
                var buf: sys.PathBuf = undefined;
                try sys.unlink(try sys.pathZ(&buf, "{s}/flock", .{rig.bin}));
            } else try rig.program("flock", "exit 66\n", .{}),
            .lock => try rig.program("flock", "if [ \"$1\" = --help ]; then echo ' -w, --timeout <secs>'; exit; fi\nexit 1\n", .{}),
            .systemd => try rig.onSystemctl("exit 1\n"),
            .release => try rig.bundleOf("0.1.0"),
            .program => try testdir.writeFile(rig.bundle, "ravine", "#!/no/such/program\n"),
        }
        var res = try rig.install(gpa);
        defer res.deinit(gpa);
        try testing.expectEqual(InstallOutcome.failed, res.outcome);
        try testing.expectEqual(row.reason, res.reason.?);
        try testing.expect(std.mem.startsWith(u8, res.detail.?, row.says));
        for ([_][]const u8{ lib_path, bin_path, unit_path }) |path| try rig.expectNone(path);
        const systemctl = rig.log("systemctl.log") catch continue;
        defer gpa.free(systemctl);
        for ([_][]const u8{ "daemon-reload", "enable", "restart" }) |word| try testing.expect(std.mem.indexOf(u8, systemctl, word) == null);
    }
}

/// Programs of `rig` that end the script at the `at`th of the calls that change the server, before it
/// does anything; and that write down each in `calls`.
fn cutAt(rig: *const Rig, at: usize) !void {
    const cut =
        \\echo "{0s} $*" >> '{1s}/calls'
        \\if [ "$(wc -l < '{1s}/calls')" -eq {2d} ]; then kill -9 "$(cat '{1s}/script')" $PPID; exit 1; fi
        \\
    ;
    try rig.program("sync", cut, .{ "sync", rig.td.path(), at });
    inline for (.{ "mv", "ln" }) |name| try rig.program(name, cut ++ "for dir in /bin /usr/bin; do if [ -x $dir/{0s} ]; then exec $dir/{0s} \"$@\"; fi; done\n", .{ name, rig.td.path(), at });
    var buf: [512]u8 = undefined;
    try rig.onSystemctl(try std.fmt.bufPrint(&buf, "case \"$2\" in daemon-reload|enable|restart)\n" ++ cut ++ ";; esac\n", .{ "systemctl", rig.td.path(), at }));
}

fn expectWhole(rig: *const Rig, dir: []const u8, was: []const u8) !void {
    var buf: [128]u8 = undefined;
    var kept_buf: sys.PathBuf = undefined;
    const kernel = try sys.readFileAlloc(testing.allocator, try sys.pathZ(&kept_buf, "{s}/{s}/vmlinux", .{ rig.home, dir }), 64);
    defer testing.allocator.free(kernel);
    if (!std.mem.eql(u8, kernel, was)) return rig.expectBundled(dir);
    for (payload_files[1..]) |payload| try rig.expectFile(try std.fmt.bufPrint(&buf, "{s}/{s}", .{ dir, payload.name }), if (std.mem.eql(u8, payload.name, "ravine-engine")) elf else was);
}

/// Runs `check(n)` for each n from 1 until one says that it was the last, eight side by side.
fn eachCut(comptime check: fn (n: usize) anyerror!bool) !void {
    const Side = struct {
        var next: std.atomic.Value(usize) = undefined;
        var last: std.atomic.Value(bool) = undefined;
        var failed: std.atomic.Value(usize) = undefined;

        fn run() void {
            while (!last.load(.seq_cst)) {
                const n = next.fetchAdd(1, .seq_cst);
                const done = check(n) catch |err| {
                    std.debug.print("cut at call {d}: {t}\n", .{ n, err });
                    failed.store(n, .seq_cst);
                    return last.store(true, .seq_cst);
                };
                if (done) last.store(true, .seq_cst);
            }
        }
    };
    Side.next = .init(1);
    Side.last = .init(false);
    Side.failed = .init(0);
    var threads: [8]std.Thread = undefined;
    for (&threads) |*thread| thread.* = try std.Thread.spawn(.{}, Side.run, .{});
    for (threads) |thread| thread.join();
    try testing.expectEqual(@as(usize, 0), Side.failed.load(.seq_cst));
}

test "an install cut at any step leaves an engine that starts, and the next one ends it" {
    const Start = enum { none, older, same };
    inline for (@typeInfo(Start).@"enum".field_names) |start_name| {
        const start = @field(Start, start_name);
        errdefer std.debug.print("a server that has: {t}\n", .{start});
        try eachCut(struct {
            fn check(n: usize) !bool {
                var rig: Rig = undefined;
                try rig.make();
                defer rig.remove();
                const before = if (start == .older) "0.1.4" else "0.2.0";
                if (start != .none) {
                    try rig.serveRelease(before, false);
                    for (payload_files[2..]) |payload| try rig.write(lib_path ++ "/" ++ before, payload.name, "before");
                }
                try cutAt(&rig, n);
                var cut = try rig.reinstall(testing.allocator);
                defer cut.deinit(testing.allocator);
                const whole = cut.outcome == .ok;
                var named_buf: [64]u8 = undefined;
                var dir_buf: [128]u8 = undefined;
                // What the unit names is there, the new one or the one from before. An install that finds
                // this release running only ends the one that was cut.
                const plain = !whole and start == .older and n % 2 == 0;
                if (unitNames(&rig, &named_buf)) |name| {
                    try expectWhole(&rig, try std.fmt.bufPrint(&dir_buf, lib_path ++ "/{s}", .{name}), "before");
                } else |err| if (start != .none or whole or err != error.NotFound) return err;

                try cutAt(&rig, 0);
                var next = if (plain) try rig.install(testing.allocator) else try rig.reinstall(testing.allocator);
                defer next.deinit(testing.allocator);
                try testing.expectEqual(InstallOutcome.ok, next.outcome);
                var link_buf: [sys.path_max]u8 = undefined;
                var name_buf: [64]u8 = undefined;
                try rig.expectPath(try std.fmt.bufPrint(&dir_buf, lib_path ++ "/{s}/ravine", .{try unitNames(&rig, &name_buf)}), try rig.linkAt(bin_path, &link_buf));
                try rig.shell("[ -z \"$(ls -A \"$HOME/.config/systemd/user\" \"$HOME/.local/bin\" | grep '^[.]')\" ]", .{});
                try rig.expectBundled(try std.fmt.bufPrint(&dir_buf, lib_path ++ "/{s}", .{try unitNames(&rig, &named_buf)}));
                try rig.expectNone(kept_path);
                var kept_buf: [256]u8 = undefined;
                if (start != .older) try testing.expectEqualStrings("", try keptCopies(&rig, &kept_buf));
                return whole;
            }
        }.check);
    }
}

test "what an install names is on the disk before it is named, and its name before the restart" {
    const gpa = testing.allocator;
    for ([_][]const u8{ "", "0.1.4", "0.2.0" }) |before| {
        errdefer std.debug.print("a server that has: {s}\n", .{before});
        var rig: Rig = undefined;
        try rig.make();
        defer rig.remove();
        if (before.len > 0) try rig.serveRelease(before, false);
        try cutAt(&rig, 0);
        var res = try rig.reinstall(gpa);
        defer res.deinit(gpa);
        try testing.expectEqual(InstallOutcome.ok, res.outcome);
        const calls = try rig.log("calls");
        defer gpa.free(calls);
        // Each rename: what it names was flushed since it was written, and is no link; and its
        // directory is before the next restart, or before the next rename of another directory.
        var lines = std.mem.splitScalar(u8, calls, '\n');
        var flushed: []const u8 = "";
        var owed: ?[]const u8 = null;
        var renames: usize = 0;
        while (lines.next()) |line| {
            var words = std.mem.tokenizeScalar(u8, line, ' ');
            const program = words.next() orelse continue;
            if (std.mem.eql(u8, program, "sync")) {
                flushed = line;
                if (owed) |dir| if (std.mem.endsWith(u8, line, dir)) {
                    owed = null;
                };
            } else if (std.mem.eql(u8, program, "mv")) {
                var from = words.next().?;
                if (std.mem.eql(u8, from, "-f")) from = words.next().?;
                const to = words.next().?;
                // The files get their name `.ready-` for an uninstall to see, and are not started by
                // it. The mark of an install was on the disk before it is taken away.
                if (std.mem.indexOf(u8, to, "/.ready-") != null) continue;
                if (std.mem.endsWith(u8, from, "/.ravine-before")) flushed = from;
                errdefer std.debug.print("{s}\nin:\n{s}", .{ line, calls });
                try testing.expectEqual(null, owed);
                if (std.mem.indexOf(u8, from, "/.local/bin/") == null) try testing.expect(std.mem.endsWith(u8, flushed, from));
                owed = to[0..std.mem.lastIndexOfScalar(u8, to, '/').?];
                renames += 1;
            } else if (std.mem.indexOf(u8, line, "restart") != null) try testing.expectEqual(null, owed);
        }
        try testing.expect(renames >= 3);
    }
}

test "installServer: tampered transfer corrupting 1 byte of ravine-helper fails SHA-256 before chmod +x and installs nothing" {
    const gpa = testing.allocator;
    var rig: Rig = undefined;
    try rig.make();
    defer rig.remove();
    try auditHashAndChmod(&rig);
    // A tar that extracts, then flips 1 byte of ravine-helper before it is hashed.
    try rig.program("tar",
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
    , .{});

    var res = try rig.install(gpa);
    defer res.deinit(gpa);
    try testing.expectEqual(InstallOutcome.hash_mismatch, res.outcome);
    try testing.expectEqualStrings("ravine-helper", res.failed_file.?);

    // Nothing was made to run, no service was touched, and none of the 3 fixed install paths was
    // made (not even a staging directory left behind).
    const audit = try rig.log("audit.log");
    defer gpa.free(audit);
    try testing.expect(std.mem.indexOf(u8, audit, "CHMOD") == null);
    const systemctl = try rig.log("systemctl.log");
    defer gpa.free(systemctl);
    for ([_][]const u8{ "daemon-reload", "enable", "restart" }) |word| try testing.expect(std.mem.indexOf(u8, systemctl, word) == null);
    for ([_][]const u8{ lib_path, bin_path, unit_path }) |path| try rig.expectNone(path);
}

test "installServer: failed service start returns service_start_failed with journalctl command" {
    const gpa = testing.allocator;
    var rig: Rig = undefined;
    try rig.make();
    defer rig.remove();
    // systemd counts the service as started, and its engine ends a moment later.
    try testdir.writeFile(rig.bundle, "ravine-engine", elf ++ "ENDS");
    var res = try rig.install(gpa);
    defer res.deinit(gpa);
    try testing.expectEqual(InstallOutcome.service_start_failed, res.outcome);
    try testing.expectEqual(Reason.none_runs, res.reason.?);
    try testing.expectEqualStrings("Ravine 0.2.0 did not start on this server, and no other release runs there now. The computers and their data are kept.", res.detail.?);
    try testing.expectEqualStrings("ssh me@gpu-box journalctl --user -u ravine-engine -n 40", res.journal_command.?);
    try rig.expectPath(bin_path, res.remote_ravine_path.?);
    try rig.expectNone(kept_path);
}

/// The bytes at `path` of the home; the caller frees them.
fn readHome(rig: *const Rig, path: []const u8) ![]u8 {
    var buf: sys.PathBuf = undefined;
    return sys.readFileAlloc(testing.allocator, try sys.pathZ(&buf, "{s}/{s}", .{ rig.home, path }), 16 * 1024);
}

const kept_path = ".local/lib/.ravine-before";

test "an engine that ends once started gives its place back" {
    const gpa = testing.allocator;
    // The one before was put there by an install, or is the person's own, with no link to it.
    for ([_]enum { installed, own, own_silent }{ .installed, .own, .own_silent }) |before| {
        errdefer std.debug.print("before: {t}\n", .{before});
        var rig: Rig = undefined;
        try rig.make();
        defer rig.remove();
        switch (before) {
            .installed => {
                try rig.serveRelease("0.1.4", false);
                try rig.mkdirs(".local/bin");
                try rig.shell("ln -s \"$HOME/" ++ lib_path ++ "/0.1.4/ravine\" \"$HOME/" ++ bin_path ++ "\"", .{});
            },
            .own, .own_silent => {
                try writeRelease(&rig, "own", "ravine 0.1.4, protocol 9");
                try rig.write(".config/systemd/user", "ravine-engine.service", "# mine\n[Service]\nExecStart=%h/own/ravine-engine --data /d\n");
                if (before == .own_silent) try rig.shell("rm \"$HOME/own/ravine\"", .{}) else try rig.shell("systemctl --user daemon-reload; systemctl --user restart ravine-engine.service", .{});
            },
        }
        const unit = try readHome(&rig, unit_path);
        defer gpa.free(unit);
        try testdir.writeFile(rig.bundle, "ravine-engine", elf ++ "ENDS");
        var res = try rig.install(gpa);
        defer res.deinit(gpa);
        try testing.expectEqual(InstallOutcome.service_start_failed, res.outcome);
        try testing.expectEqual(Reason.went_back, res.reason.?);
        try testing.expectEqualStrings(if (before == .own_silent) "Ravine 0.2.0 did not start on this server, so what ran before runs there again." else "Ravine 0.2.0 did not start on this server, so 0.1.4 runs there again.", res.detail.?);
        if (before == .own_silent) try testing.expectEqual(null, res.found_version) else try testing.expectEqualStrings("0.1.4", res.found_version.?);
        try testing.expect(res.journal_command != null);
        if (before == .own_silent) {
            // Nothing can ask it, so it answers by going on: that takes seconds, and not two minutes.
            const systemctl = try rig.log("systemctl.log");
            defer gpa.free(systemctl);
            try testing.expect(std.mem.count(u8, systemctl, "SubState") < 30);
        }
        // The service is what it was, to the byte, and runs; nothing else is left.
        try rig.expectFile(unit_path, unit);
        try rig.shell("systemctl --user is-active", .{});
        var link_buf: [sys.path_max]u8 = undefined;
        if (before == .installed) try rig.expectPath(lib_path ++ "/0.1.4/ravine", try rig.linkAt(bin_path, &link_buf)) else try rig.expectNone(bin_path);
        try rig.expectNone(lib_path ++ "/0.2.0");
        try rig.expectNone(kept_path);
        var after = try rig.check(gpa);
        defer after.deinit(gpa);
        try testing.expect(!after.cut_install);
    }
}

test "a service of the person's own that is set up elsewhere gets its place back" {
    const gpa = testing.allocator;
    const elsewhere = ".local/share/systemd/user";
    for ([_]enum { ends, cut, starts }{ .ends, .cut, .starts }) |how| {
        errdefer std.debug.print("{t}\n", .{how});
        var rig: Rig = undefined;
        try rig.make();
        defer rig.remove();
        try writeRelease(&rig, "own", "ravine 0.1.4, protocol 9");
        const unit = "# mine\n[Service]\nExecStart=%h/own/ravine-engine --data /d\n";
        try rig.write(elsewhere, "ravine-engine.service", unit);
        try rig.shell("systemctl --user daemon-reload; systemctl --user restart ravine-engine.service", .{});
        if (how != .starts) try testdir.writeFile(rig.bundle, "ravine-engine", elf ++ "ENDS");
        // Cut as the person's is started again: the next install has that to do.
        if (how == .cut) try rig.onSystemctl("if [ \"$2\" = restart ] && [ ! -f \"$HOME/" ++ unit_path ++ "\" ]; then kill -9 \"$(cat \"$T/script\")\"; exit 1; fi\n");
        var res = try rig.install(gpa);
        defer res.deinit(gpa);
        var runs_buf: [64]u8 = undefined;
        if (how == .starts) {
            try testing.expectEqual(InstallOutcome.ok, res.outcome);
            try testing.expectEqualStrings("0.2.0", try runsThere(&rig, &runs_buf));
            continue;
        }
        if (how == .cut) {
            try rig.onSystemctl("");
            var next = try rig.install(gpa);
            defer next.deinit(gpa);
            try testing.expectEqual(Reason.went_back, next.reason.?);
        } else {
            try testing.expectEqual(Reason.went_back, res.reason.?);
            try testing.expectEqualStrings("Ravine 0.2.0 did not start on this server, so 0.1.4 runs there again.", res.detail.?);
        }
        try testing.expectEqualStrings("own", try runsThere(&rig, &runs_buf));
        try rig.expectFile(elsewhere ++ "/ravine-engine.service", unit);
        try rig.expectNone(unit_path);
        try rig.expectNone(bin_path);
        try rig.expectNone(kept_path);
    }
}

test "an engine that ends once started keeps its place over data only it reads" {
    const gpa = testing.allocator;
    var rig: Rig = undefined;
    try rig.make();
    defer rig.remove();
    try rig.serveRelease("0.1.4", false);
    // The new one changes the form of the data before it ends: the one before does not start again.
    try rig.onSystemctl("if [ \"$2\" = restart ]; then for dir in \"$HOME/" ++ lib_path ++ "\"/*; do printf '\\177ELFENDS' > \"$dir/ravine-engine\"; done; fi\n");
    var res = try rig.install(gpa);
    defer res.deinit(gpa);
    try testing.expectEqual(InstallOutcome.service_start_failed, res.outcome);
    try testing.expectEqual(Reason.none_runs, res.reason.?);
    var named_buf: [64]u8 = undefined;
    try testing.expectEqualStrings("0.2.0", try unitNames(&rig, &named_buf));
    var link_buf: [sys.path_max]u8 = undefined;
    try rig.expectPath(lib_path ++ "/0.2.0/ravine", try rig.linkAt(bin_path, &link_buf));
    // The one before is still there, for whoever has its data; and nothing is left to settle.
    try rig.expectFile(lib_path ++ "/0.1.4/ravine-engine", elf ++ "ENDS");
    try rig.expectNone(kept_path);
}

/// What runs on the server of `rig`: the release of the engine whose process is alive, or nothing.
fn runsThere(rig: *const Rig, buf: []u8) ![]const u8 {
    try rig.shell("rm -f '{0s}/runs'; if [ -f '{0s}/main' ] && kill -0 \"$(cat '{0s}/main')\" 2>/dev/null; then ps -o args= -p \"$(cat '{0s}/main')\" | sed 's|/ravine-engine .*||; s|.*/||' > '{0s}/runs'; else : > '{0s}/runs'; fi", .{rig.td.path()});
    const text = try rig.log("runs");
    defer testing.allocator.free(text);
    const name = std.mem.trimEnd(u8, text, "\n");
    @memcpy(buf[0..name.len], name);
    return buf[0..name.len];
}

/// What an install that systemd did not do as asked says is so: what runs is named, and a release
/// that starts here is in place, or kept beside the one that is.
fn expectTold(rig: *const Rig, res: *const InstallResult) !void {
    var runs_buf: [64]u8 = undefined;
    const runs = try runsThere(rig, &runs_buf);
    const says = res.detail orelse "";
    errdefer std.debug.print("runs: {s}, reason: {?t}, says: {s}\n", .{ runs, res.reason, says });
    if (std.mem.eql(u8, runs, "0.2.0")) {
        // It may have written its data: nothing older is what the machine starts next.
        var unit_buf: [64]u8 = undefined;
        try testing.expectEqualStrings("0.2.0", try unitNames(rig, &unit_buf));
    }
    if (res.outcome == .ok) return testing.expectEqualStrings("0.2.0", runs);
    // It was silent before anything was changed.
    if (res.reason) |reason| if (reason == .no_systemd) return testing.expectEqualStrings("0.1.4", runs);
    var named_buf: [96]u8 = undefined;
    if (std.mem.indexOf(u8, says, "no engine is known to run there") != null or std.mem.indexOf(u8, says, "no other release runs there now") != null) {
        try testing.expectEqualStrings("", runs);
    } else if (runs.len > 0) {
        try testing.expect(std.mem.indexOf(u8, says, try std.fmt.bufPrint(&named_buf, "{s} runs there", .{runs})) != null);
    }
    try rig.shell("for unit in \"$HOME/" ++ unit_path ++ "\" \"$HOME/" ++ kept_path ++ "/unit\"; do" ++
        " engine=$(sed -n 's|^ExecStart=%h/||p' \"$unit\" 2>/dev/null | sed 's| .*||'); if [ -n \"$engine\" ] && [ -x \"$HOME/$engine\" ] && ! grep -q ENDS \"$HOME/$engine\"; then exit 0; fi; done; exit 1", .{});
}

test "a step that systemd refuses every time is no engine that ended" {
    const gpa = testing.allocator;
    for ([_]struct { step: []const u8, starts: bool }{
        .{ .step = "daemon-reload", .starts = true }, .{ .step = "daemon-reload", .starts = false },
        .{ .step = "enable", .starts = true },        .{ .step = "enable", .starts = false },
        .{ .step = "restart", .starts = true },       .{ .step = "restart", .starts = false },
    }) |row| {
        errdefer std.debug.print("{s} fails, the new engine starts: {}\n", .{ row.step, row.starts });
        var rig: Rig = undefined;
        try rig.make();
        defer rig.remove();
        try rig.serveRelease("0.1.4", false);
        if (!row.starts) try testdir.writeFile(rig.bundle, "ravine-engine", elf ++ "ENDS");
        const unit = try readHome(&rig, unit_path);
        defer gpa.free(unit);
        var lines_buf: [128]u8 = undefined;
        try rig.onSystemctl(try std.fmt.bufPrint(&lines_buf, "if [ \"$2\" = {s} ]; then exit 1; fi\n", .{row.step}));
        var res = try rig.install(gpa);
        defer res.deinit(gpa);
        try testing.expectEqual(InstallOutcome.failed, res.outcome);
        try testing.expectEqualStrings("systemd_failed", @tagName(res.reason.?));
        var says_buf: [128]u8 = undefined;
        try testing.expect(std.mem.indexOf(u8, res.detail.?, try std.fmt.bufPrint(&says_buf, "systemctl --user {s}", .{row.step})) != null);
        // The one from before was not touched, and it is what the machine starts again.
        try expectTold(&rig, &res);
        try rig.expectFile(unit_path, unit);
        var runs_buf: [64]u8 = undefined;
        try testing.expectEqualStrings("0.1.4", try runsThere(&rig, &runs_buf));
        // Once systemd does as asked, the next install does what this one was for.
        try rig.onSystemctl("");
        var next = try rig.install(gpa);
        defer next.deinit(gpa);
        if (row.starts) try testing.expectEqual(InstallOutcome.ok, next.outcome) else try testing.expectEqual(Reason.went_back, next.reason.?);
        try testing.expectEqualStrings(if (row.starts) "0.2.0" else "0.1.4", try runsThere(&rig, &runs_buf));
        try rig.expectNone(kept_path);
    }
}

test "a systemd that is silent from any call on leaves an engine, and the install says which runs" {
    const calls = 36;
    try testdir.runCasesParallel(2 * calls, {}, struct {
        fn run(idx: usize, gpa: std.mem.Allocator, _: void) !void {
            const starts = idx % 2 == 0;
            const n = idx / 2 + 1;
            errdefer std.debug.print("silent from call {d} on, the new engine starts: {}\n", .{ n, starts });
            var rig: Rig = undefined;
            try rig.make();
            defer rig.remove();
            try rig.serveRelease("0.1.4", false);
            if (!starts) try testdir.writeFile(rig.bundle, "ravine-engine", elf ++ "ENDS");
            var lines_buf: [256]u8 = undefined;
            try rig.onSystemctl(try std.fmt.bufPrint(&lines_buf, "N=$(($(cat \"$T/calls\" 2>/dev/null || echo 0) + 1))\necho $N > \"$T/calls\"\nif [ $N -ge {d} ]; then exit 1; fi\n", .{n}));
            var res = try rig.install(gpa);
            defer res.deinit(gpa);
            try rig.onSystemctl("");
            try expectTold(&rig, &res);
            // The last of them is past the last call of a whole install.
            if (n == calls) try testing.expect(res.outcome == .ok or res.reason.? == .went_back);
            var next = try rig.install(gpa);
            defer next.deinit(gpa);
            errdefer std.debug.print("then: {t} {?t} {?s}\n", .{ next.outcome, next.reason, next.detail });
            if (starts) try testing.expectEqual(InstallOutcome.ok, next.outcome) else try testing.expectEqual(Reason.went_back, next.reason.?);
            var runs_buf: [64]u8 = undefined;
            try testing.expectEqualStrings(if (starts) "0.2.0" else "0.1.4", try runsThere(&rig, &runs_buf));
            try rig.expectNone(kept_path);
        }
    }.run);
}

test "an install that was cut stays as it is while systemd refuses to settle it" {
    const gpa = testing.allocator;
    for ([_][]const u8{ "daemon-reload", "restart" }) |step| {
        errdefer std.debug.print("{s} fails\n", .{step});
        var rig: Rig = undefined;
        try rig.make();
        defer rig.remove();
        try rig.serveRelease("0.1.4", false);
        // Cut once its engine runs, and may have answered since. It ended by the time it is restarted.
        try rig.onSystemctl("if [ \"$2\" = show ] && grep -q ' restart ' \"$T/systemctl.log\"; then kill -9 \"$(cat \"$T/script\")\"; exit 1; fi\n");
        try rig.shell("rm -f '{s}/systemctl.log'", .{rig.td.path()});
        var cut = try rig.install(gpa);
        defer cut.deinit(gpa);
        try testing.expect(cut.outcome != .ok);
        if (std.mem.eql(u8, step, "restart")) {
            try rig.onSystemctl("");
            try rig.shell("systemctl --user stop ravine-engine.service", .{});
        }
        var lines_buf: [128]u8 = undefined;
        try rig.onSystemctl(try std.fmt.bufPrint(&lines_buf, "if [ \"$2\" = {s} ]; then exit 1; fi\n", .{step}));
        var res = try rig.install(gpa);
        defer res.deinit(gpa);
        try testing.expectEqualStrings("systemd_failed", @tagName(res.reason.?));
        try expectTold(&rig, &res);
        var named_buf: [64]u8 = undefined;
        try testing.expectEqualStrings("0.2.0", try unitNames(&rig, &named_buf));
        try rig.onSystemctl("");
        var next = try rig.install(gpa);
        defer next.deinit(gpa);
        try testing.expectEqual(InstallOutcome.ok, next.outcome);
        try rig.expectNone(kept_path);
    }
}

test "an engine that something else than an install started is not set back by the next one" {
    const gpa = testing.allocator;
    for ([_]struct { version: []const u8, reason: ?Reason = null }{
        .{ .version = "0.2.0" },
        .{ .version = "0.1.4", .reason = .newer_installed },
    }) |row| {
        errdefer std.debug.print("the next one is of {s}\n", .{row.version});
        var rig: Rig = undefined;
        try rig.make();
        defer rig.remove();
        try rig.serveRelease("0.1.4", false);
        const unit = try readHome(&rig, unit_path);
        defer gpa.free(unit);
        // Systemd goes silent once it read the new unit. The one from before is put back, unread.
        try rig.onSystemctl("if [ \"$2\" = enable ]; then : > \"$T/silent\"; fi\nif [ -e \"$T/silent\" ]; then exit 1; fi\n");
        var res = try rig.install(gpa);
        defer res.deinit(gpa);
        try testing.expectEqual(Reason.systemd_failed, res.reason.?);
        try rig.expectFile(unit_path, unit);
        try rig.onSystemctl("");
        try rig.shell("systemctl --user restart ravine-engine.service; cp '{0s}/main' '{0s}/started-by-hand'", .{rig.td.path()});
        var runs_buf: [64]u8 = undefined;
        try testing.expectEqualStrings("0.2.0", try runsThere(&rig, &runs_buf));

        try rig.bundleOf(row.version);
        var next = try installServer(gpa, .{ .ssh_target = "me@gpu-box", .version = row.version, .local_protocol = 9, .bundle_dir = rig.bundle, .ssh_path = rig.ssh });
        defer next.deinit(gpa);
        try testing.expectEqual(row.reason, next.reason);
        try testing.expectEqual(if (row.reason == null) InstallOutcome.ok else .failed, next.outcome);
        // It is the very engine that was started then, and what the machine starts next.
        try rig.shell("cmp '{0s}/main' '{0s}/started-by-hand'", .{rig.td.path()});
        try testing.expectEqualStrings("0.2.0", try runsThere(&rig, &runs_buf));
        var named_buf: [64]u8 = undefined;
        try testing.expectEqualStrings("0.2.0", try unitNames(&rig, &named_buf));
        try rig.expectNone(kept_path);
    }
}

test "an engine that is slow is settled by the next install, and not restarted" {
    const gpa = testing.allocator;
    for ([_]bool{ true, false }) |answers_later| {
        var rig: Rig = undefined;
        try rig.make();
        defer rig.remove();
        try rig.serveRelease("0.1.4", false);
        try testdir.writeFile(rig.td.path(), "slow", "");
        var res = try rig.install(gpa);
        defer res.deinit(gpa);
        try testing.expectEqual(InstallOutcome.failed, res.outcome);
        try testing.expectEqual(Reason.still_starting, res.reason.?);
        try testing.expectEqualStrings("Ravine 0.2.0 is on this server and its engine started, but it does not answer yet. " ++ Reason.way_out, res.detail.?);
        // A check says that it is not settled, and an install is what does it.
        try rig.program("uname", "if [ \"$1\" = -m ]; then echo x86_64; else echo Linux; fi\n", .{});
        var before = try rig.check(gpa);
        defer before.deinit(gpa);
        try testing.expect(before.cut_install);
        try testing.expectEqual(VersionRelation.same, before.relation.?);
        try rig.shell("rm -f '{s}/systemctl.log'", .{rig.td.path()});
        if (answers_later) {
            try rig.shell("rm '{s}/slow'", .{rig.td.path()});
            var next = try rig.install(gpa);
            defer next.deinit(gpa);
            try testing.expectEqual(InstallOutcome.ok, next.outcome);
            const systemctl = try rig.log("systemctl.log");
            defer gpa.free(systemctl);
            try testing.expect(std.mem.indexOf(u8, systemctl, "restart") == null);
        } else {
            // It ended since: the one before gets its place back, and then this one is tried again.
            try rig.shell("rm '{0s}/slow'; systemctl --user stop ravine-engine.service; printf '\\177ELFENDS' > \"$HOME/" ++ lib_path ++ "/0.2.0/ravine-engine\"", .{rig.td.path()});
            var next = try rig.install(gpa);
            defer next.deinit(gpa);
            try testing.expectEqual(InstallOutcome.ok, next.outcome);
            var named_buf: [64]u8 = undefined;
            try testing.expectEqualStrings("0.2.0~2", try unitNames(&rig, &named_buf));
        }
        try rig.expectNone(kept_path);
        var after = try rig.check(gpa);
        defer after.deinit(gpa);
        try testing.expect(!after.cut_install);
    }
}

test "a newer release takes the place of an engine that runs and does not answer" {
    const gpa = testing.allocator;
    const Case = struct { marked: bool, starts: bool };
    const cases = [_]Case{ .{ .marked = true, .starts = true }, .{ .marked = true, .starts = false }, .{ .marked = false, .starts = true }, .{ .marked = false, .starts = false } };
    try testdir.runCasesParallel(cases.len, {}, struct {
        fn run(idx: usize, _: std.mem.Allocator, _: void) !void {
            const case = cases[idx];
            errdefer std.debug.print("{}\n", .{case});
            var rig: Rig = undefined;
            try rig.make();
            defer rig.remove();
            try rig.serveRelease("0.1.4", false);
            try testdir.writeFile(rig.td.path(), "slow", "");
            var hung = try rig.install(gpa);
            defer hung.deinit(gpa);
            try testing.expectEqual(Reason.still_starting, hung.reason.?);
            try testing.expect(std.mem.indexOf(u8, hung.detail.?, "install a newer release, or uninstall Ravine there and set it up again") != null);
            if (!case.marked) try rig.shell("rm -rf \"$HOME/" ++ kept_path ++ "\"", .{});
            var runs_buf: [64]u8 = undefined;
            if (case.marked) {
                // The same release is still told so, and an older one changes nothing.
                var again = try rig.reinstall(gpa);
                defer again.deinit(gpa);
                try testing.expectEqual(Reason.still_starting, again.reason.?);
                try rig.bundleOf("0.1.9");
                var older = try installServer(gpa, .{ .ssh_target = "me@gpu-box", .version = "0.1.9", .local_protocol = 9, .bundle_dir = rig.bundle, .ssh_path = rig.ssh });
                defer older.deinit(gpa);
                try testing.expectEqual(Reason.newer_installed, older.reason.?);
                try testing.expectEqualStrings("0.2.0", try runsThere(&rig, &runs_buf));
            }
            // The engine of the newer one is asked by its own `ravine`, which has an answer.
            try testdir.writeFile(rig.bundle, "ravine", "#!/bin/sh\nif [ \"$1\" = --version ]; then echo 'ravine 0.3.0, protocol 9'; fi\n");
            if (!case.starts) try testdir.writeFile(rig.bundle, "ravine-engine", elf ++ "ENDS");
            var res = try installServer(gpa, .{ .ssh_target = "me@gpu-box", .version = "0.3.0", .local_protocol = 9, .bundle_dir = rig.bundle, .ssh_path = rig.ssh });
            defer res.deinit(gpa);
            errdefer std.debug.print("{t} {?t} {?s}\n", .{ res.outcome, res.reason, res.detail });
            if (case.starts) try testing.expectEqual(InstallOutcome.ok, res.outcome) else try testing.expectEqual(Reason.went_back, res.reason.?);
            // It goes back to the release that answered last, as far as the mark knows it.
            try testing.expectEqualStrings(if (case.starts) "0.3.0" else if (case.marked) "0.1.4" else "0.2.0", try runsThere(&rig, &runs_buf));
            try rig.expectNone(kept_path);
        }
    }.run);
}

test "a newer release that was cut as it took the place of one that hangs is settled by the next install" {
    const gpa = testing.allocator;
    // Cut before each of the renames that change the mark, the unit and the link.
    try testdir.runCasesParallel(8, {}, struct {
        fn run(idx: usize, _: std.mem.Allocator, _: void) !void {
            errdefer std.debug.print("cut before rename {d}\n", .{idx});
            var rig: Rig = undefined;
            try rig.make();
            defer rig.remove();
            try rig.serveRelease("0.1.4", false);
            try testdir.writeFile(rig.td.path(), "slow", "");
            var hung = try rig.install(gpa);
            defer hung.deinit(gpa);
            try rig.program("mv",
                \\case "$*" in
                \\  *ravine-before*|*ravine-engine.service*|*/bin/ravine)
                \\    N=$(cat '{0s}/renames' 2>/dev/null || echo 0)
                \\    if [ "$N" = {1d} ]; then kill -9 "$(cat '{0s}/script')"; exit 1; fi
                \\    echo $((N + 1)) > '{0s}/renames' ;;
                \\esac
                \\exec /bin/mv "$@"
                \\
            , .{ rig.td.path(), idx });
            try testdir.writeFile(rig.bundle, "ravine", "#!/bin/sh\nif [ \"$1\" = --version ]; then echo 'ravine 0.3.0, protocol 9'; fi\n");
            const opts: InstallOptions = .{ .ssh_target = "me@gpu-box", .version = "0.3.0", .local_protocol = 9, .bundle_dir = rig.bundle, .ssh_path = rig.ssh };
            var cut = try installServer(gpa, opts);
            defer cut.deinit(gpa);
            // Whatever was cut, the unit in place is one of the mark's two, so the next install knows
            // what to do with it.
            if (cut.outcome != .ok) try rig.shell("cmp -s \"$HOME/{0s}\" \"$HOME/{1s}/unit\" || cmp -s \"$HOME/{0s}\" \"$HOME/{1s}/tried\"", .{ unit_path, kept_path });
            try rig.program("mv", "exec /bin/mv \"$@\"\n", .{});
            var next = try installServer(gpa, opts);
            defer next.deinit(gpa);
            errdefer std.debug.print("{t} {?t} {?s}\n", .{ next.outcome, next.reason, next.detail });
            try testing.expectEqual(InstallOutcome.ok, next.outcome);
            var runs_buf: [64]u8 = undefined;
            try testing.expect(std.mem.startsWith(u8, try runsThere(&rig, &runs_buf), "0.3.0"));
            try rig.expectNone(kept_path);
        }
    }.run);
}

test "an install that cannot write the service leaves what ran, and none of its files" {
    const gpa = testing.allocator;
    // The disk is full once the files are there: for the mark, for the unit, or for the link.
    for ([_][]const u8{ "*before.*", "*service.tmp*", "*ravine.tmp*" }) |at| for ([_]bool{ true, false }) |first| {
        errdefer std.debug.print("at: {s}, a first install: {}\n", .{ at, first });
        var rig: Rig = undefined;
        try rig.make();
        defer rig.remove();
        if (!first) try rig.serveRelease("0.1.4", false);
        try rig.mkdirs(".local/bin");
        if (!first) try rig.shell("ln -s \"$HOME/" ++ lib_path ++ "/0.1.4/ravine\" \"$HOME/" ++ bin_path ++ "\"", .{});
        const unit = if (first) try gpa.dupe(u8, "") else try readHome(&rig, unit_path);
        defer gpa.free(unit);
        inline for (.{ "cp", "ln" }) |name| try rig.program(name, "case \"$*\" in {s}) exit 1 ;; esac\nexec /bin/{s} \"$@\"\n", .{ at, name });
        var res = try rig.install(gpa);
        defer res.deinit(gpa);
        try testing.expectEqual(InstallOutcome.failed, res.outcome);
        if (first) {
            try testing.expectEqualStrings("the service or the link to it could not be written, so nothing was installed", res.detail.?);
            for ([_][]const u8{ unit_path, bin_path, lib_path ++ "/0.2.0", kept_path }) |path| try rig.expectNone(path);
            continue;
        }
        try testing.expectEqualStrings("the service or the link to it could not be written, so what the server ran before was left there", res.detail.?);
        try rig.expectFile(unit_path, unit);
        var link_buf: [sys.path_max]u8 = undefined;
        try rig.expectPath(lib_path ++ "/0.1.4/ravine", try rig.linkAt(bin_path, &link_buf));
        try rig.shell("systemctl --user is-active", .{});
        try rig.expectNone(lib_path ++ "/0.2.0");
        try rig.expectNone(kept_path);
    };
}

test "an engine that is not the one its service names is not told as the release that is there" {
    const gpa = testing.allocator;
    var rig: Rig = undefined;
    try rig.make();
    defer rig.remove();
    try rig.serveRelease("0.1.4", false);
    // An install that was cut before its restart, and left no mark: systemd has read the new unit, and
    // the engine from before runs on and answers.
    try rig.serveRelease("0.2.0", true);
    try rig.shell("systemctl --user daemon-reload", .{});
    var runs_buf: [64]u8 = undefined;
    try testing.expectEqualStrings("0.1.4", try runsThere(&rig, &runs_buf));
    var res = try rig.install(gpa);
    defer res.deinit(gpa);
    try testing.expectEqual(InstallOutcome.ok, res.outcome);
    try testing.expect(std.mem.startsWith(u8, try runsThere(&rig, &runs_buf), "0.2.0"));
}

test "an install is refused where a drop-in names the engine, before anything is changed" {
    const gpa = testing.allocator;
    const dir = ".config/systemd/user/ravine-engine.service.d";
    // A drop-in of another kind is no obstacle.
    for ([_]struct { text: []const u8, meanwhile: bool = false, refused: bool }{
        .{ .text = "[Service]\nExecStart=\nExecStart=%h/own/ravine-engine --data /d\n", .refused = true },
        .{ .text = "[Service]\nExecStart=\nExecStart=%h/own/ravine-engine --data /d\n", .meanwhile = true, .refused = true },
        .{ .text = "[Service]\nMemoryMax=8G\n# ExecStart=/bin/true\n", .refused = false },
    }) |row| {
        errdefer std.debug.print("meanwhile: {}, {s}\n", .{ row.meanwhile, row.text });
        var rig: Rig = undefined;
        try rig.make();
        defer rig.remove();
        try rig.serveRelease("0.1.4", false);
        try writeRelease(&rig, "own", "ravine 0.1.4, protocol 9");
        if (row.meanwhile) {
            // It comes while the files are sent, and is not loaded yet.
            try rig.write("theirs", "own.conf", row.text);
            try rig.program("sha256sum", "mkdir -p \"$HOME/" ++ dir ++ "\"; cp \"$HOME/theirs/own.conf\" \"$HOME/" ++ dir ++ "/own.conf\"\nif [ -x /usr/bin/sha256sum ]; then exec /usr/bin/sha256sum \"$@\"; fi\nexec /usr/bin/shasum -a 256 \"$@\"\n", .{});
        } else {
            try rig.write(dir, "own.conf", row.text);
            try rig.shell("systemctl --user daemon-reload; systemctl --user restart ravine-engine.service", .{});
        }
        const unit = try readHome(&rig, unit_path);
        defer gpa.free(unit);
        var runs_buf: [64]u8 = undefined;
        const ran = try gpa.dupe(u8, try runsThere(&rig, &runs_buf));
        defer gpa.free(ran);
        try rig.program("uname", "if [ \"$1\" = -m ]; then echo x86_64; else echo Linux; fi\n", .{});
        var checked = try rig.check(gpa);
        defer checked.deinit(gpa);
        var res = try rig.install(gpa);
        defer res.deinit(gpa);
        errdefer std.debug.print("{?t}: {?s}\n{?s}\n", .{ res.reason, res.detail, checked.refusal });
        if (!row.refused) {
            try testing.expectEqual(InstallOutcome.ok, res.outcome);
            try testing.expectEqual(null, checked.refusal);
            continue;
        }
        try testing.expectEqual(InstallOutcome.failed, res.outcome);
        try testing.expectEqual(Reason.engine_unknown, res.reason.?);
        try testing.expect(std.mem.startsWith(u8, res.detail.?, "The file /"));
        try testing.expect(std.mem.indexOf(u8, res.detail.?, dir ++ "/own.conf on this server names the engine that ravine-engine.service starts") != null);
        // The check says the same words, once the drop-in is there.
        if (!row.meanwhile) try testing.expectEqualStrings(res.detail.?, checked.refusal.?);
        try rig.expectFile(unit_path, unit);
        try testing.expectEqualStrings(ran, try runsThere(&rig, &runs_buf));
        try rig.expectNone(lib_path ++ "/0.2.0");
        try rig.expectNone(kept_path);
    }
}

test "an install that ends at sight removes what one that was cut left, and nothing of one under way" {
    const gpa = testing.allocator;
    var rig: Rig = undefined;
    try rig.make();
    defer rig.remove();
    try rig.serveRelease("0.3.0", false);
    // The number of a process that is no more, and of one that runs.
    const gone = goneProcess();
    const alive = c.getpid();
    for ([_]struct { c_int, []const u8 }{ .{ gone, "gone" }, .{ alive, "alive" } }) |of| {
        try rig.shell("mkdir \"$HOME/" ++ kept_path ++ ".{0d}\" && echo {1s} > \"$HOME/" ++ kept_path ++ ".{0d}/tried\" && echo {1s} > \"$HOME/.config/systemd/user/.ravine-engine.service.tmp.{0d}\" && mkdir -p \"$HOME/.local/bin\" && ln -s {1s} \"$HOME/.local/bin/.ravine.tmp.{0d}\"", .{ of[0], of[1] });
    }
    // A copy whose last file was removed; and what is no install's, or not empty.
    try rig.shell("cd \"$HOME/" ++ lib_path ++ "\" && mkdir 0.1.4 0.2.0~3 notes 0.1.5 && touch 0.1.5/mine", .{});
    var res = try rig.install(gpa);
    defer res.deinit(gpa);
    try testing.expectEqual(Reason.newer_installed, res.reason.?);
    inline for (.{ kept_path ++ ".", ".config/systemd/user/.ravine-engine.service.tmp.", ".local/bin/.ravine.tmp." }) |left| {
        try rig.shell("[ ! -e \"$HOME/{0s}{1d}\" ] && [ ! -L \"$HOME/{0s}{1d}\" ]", .{ left, gone });
        try rig.shell("[ -e \"$HOME/{0s}{1d}\" ] || [ -L \"$HOME/{0s}{1d}\" ]", .{ left, alive });
    }
    try rig.shell("[ \"$(ls \"$HOME/" ++ lib_path ++ "\" | tr '\\n' ' ')\" = '0.1.5 0.3.0 notes ' ]", .{});
}

test "an answer of systemd that is missing once changes nothing of what an install does" {
    try testdir.runCasesParallel(20, {}, struct {
        fn run(idx: usize, gpa: std.mem.Allocator, _: void) !void {
            errdefer std.debug.print("without answer {d}\n", .{idx + 1});
            var rig: Rig = undefined;
            try rig.make();
            defer rig.remove();
            try rig.serveRelease("0.1.4", false);
            var lines_buf: [256]u8 = undefined;
            try rig.onSystemctl(try std.fmt.bufPrint(&lines_buf, "if [ \"$2\" = show ]; then N=$(($(cat \"$T/shows\" 2>/dev/null || echo 0) + 1)); echo $N > \"$T/shows\"; if [ $N = {d} ]; then exit 1; fi; fi\n", .{idx + 1}));
            var res = try rig.install(gpa);
            defer res.deinit(gpa);
            errdefer std.debug.print("{?t}: {?s}\n", .{ res.reason, res.detail });
            try testing.expectEqual(InstallOutcome.ok, res.outcome);
            var runs_buf: [64]u8 = undefined;
            try testing.expectEqualStrings("0.2.0", try runsThere(&rig, &runs_buf));
        }
    }.run);
}

test "what a server lacks for an install is told as what it is: another flock, or room on the disk" {
    const gpa = testing.allocator;
    const full = "case \"$*\" in {s}) echo 'mkdir: cannot create directory: No space left on device' >&2; exit 1 ;; esac\nexec /bin/mkdir \"$@\"\n";
    const Case = struct { what: enum { other_flock, no_room_for_programs, no_room_for_files, no_room_for_list, no_room_to_unpack, not_writable }, reason: ?Reason, says: []const u8 };
    const cases = [_]Case{
        .{ .what = .other_flock, .reason = .no_flock, .says = "The program flock, of the package util-linux, is missing" },
        .{ .what = .no_room_for_programs, .reason = .disk_full, .says = "The disk of this server is full" },
        .{ .what = .no_room_for_files, .reason = .disk_full, .says = "The disk of this server is full" },
        .{ .what = .no_room_for_list, .reason = .disk_full, .says = "The disk of this server is full" },
        .{ .what = .no_room_to_unpack, .reason = .disk_full, .says = "The disk of this server is full" },
        .{ .what = .not_writable, .reason = null, .says = "~/.local/lib/ravine could not be written on this server" },
    };
    for (cases) |case| {
        errdefer std.debug.print("{t}\n", .{case.what});
        var rig: Rig = undefined;
        try rig.make();
        defer rig.remove();
        switch (case.what) {
            // As busybox has it: with no `-w`, which it refuses with the end of a lock that is held.
            .other_flock => try rig.program("flock", "case \"$*\" in *--help*|*-w*) echo 'Usage: flock [-sxun] FD | {{ FILE [-c] PROG ARGS }}' >&2; exit 1 ;; esac\nexit 0\n", .{}),
            .no_room_for_programs => try rig.program("mkdir", full, .{"*/.local/lib/ravine*"}),
            .no_room_for_files => try rig.program("mkdir", full, .{"*/.staging-*"}),
            // The directory of the files takes none, and what says why is what writes there.
            .no_room_for_list => {
                try rig.program("mkdir", "case \"$*\" in *.staging-*) shift 2; exec /bin/mkdir -m 0500 \"$@\" ;; esac\nexec /bin/mkdir \"$@\"\n", .{});
                try rig.program("tee", "cat >/dev/null; echo 'tee: No space left on device' >&2; exit 1\n", .{});
            },
            .no_room_to_unpack => try rig.program("tar", "cat >/dev/null; echo 'tar: ravine: Cannot write: No space left on device' >&2; exit 2\n", .{}),
            .not_writable => try rig.write(".local/lib", "ravine", "a file"),
        }
        var res = try rig.install(gpa);
        defer res.deinit(gpa);
        errdefer std.debug.print("{t} {?t}: {?s}\n", .{ res.outcome, res.reason, res.detail });
        try testing.expectEqual(InstallOutcome.failed, res.outcome);
        try testing.expectEqual(case.reason, res.reason);
        try testing.expect(std.mem.startsWith(u8, res.detail.?, case.says));
        if (case.what != .not_writable) try rig.expectNone(lib_path);
        try rig.expectNone(unit_path);
    }
}

test "an engine at a path with other letters is asked by that path" {
    const gpa = testing.allocator;
    var rig: Rig = undefined;
    try rig.make();
    defer rig.remove();
    try writeRelease(&rig, "\u{f6}wn", "ravine 0.2.0, protocol 9");
    // It answers, as `ask-engine` does, when it is reached.
    try rig.shell("printf '#!/bin/sh\\nif [ \"$1\" != --version ]; then exec ask-engine; fi\\necho ravine 0.2.0, protocol 9\\n' > \"$HOME/\u{f6}wn/ravine\"", .{});
    try rig.write(".config/systemd/user", "ravine-engine.service", "[Service]\nExecStart=%h/\u{f6}wn/ravine-engine --driver helper\n");
    try rig.shell("systemctl --user daemon-reload; systemctl --user restart ravine-engine.service", .{});
    try rig.program("tar", "echo sent >> '{s}/tar.log'\nexit 1\n", .{rig.td.path()});
    var res = try rig.install(gpa);
    defer res.deinit(gpa);
    // It is there already, so nothing is sent. The path is told cleaned, as all a server says is.
    try testing.expectEqual(InstallOutcome.ok, res.outcome);
    try testing.expect(std.mem.endsWith(u8, res.remote_ravine_path.?, "/home/??wn/ravine"));
    try rig.program("uname", "if [ \"$1\" = -m ]; then echo x86_64; else echo Linux; fi\n", .{});
    var checked = try rig.check(gpa);
    defer checked.deinit(gpa);
    try testing.expectEqualStrings("0.2.0", checked.installed_version.?);
    try testing.expect(std.mem.endsWith(u8, checked.installed_ravine_path.?, "/home/??wn/ravine"));
}

test "a service systemd did not read again is not told as started" {
    const gpa = testing.allocator;
    // It keeps the unit from before, whose engine starts and answers: once it says so, once it does not.
    for ([_]struct { exit: u8, outcome: InstallOutcome, reason: Reason }{
        .{ .exit = 1, .outcome = .failed, .reason = .systemd_failed },
        .{ .exit = 0, .outcome = .service_start_failed, .reason = .went_back },
    }) |row| {
        errdefer std.debug.print("daemon-reload ends with {d}\n", .{row.exit});
        var rig: Rig = undefined;
        try rig.make();
        defer rig.remove();
        try rig.serveRelease("0.1.4", false);
        var lines_buf: [128]u8 = undefined;
        try rig.onSystemctl(try std.fmt.bufPrint(&lines_buf, "if [ \"$2\" = daemon-reload ] && [ ! -e \"$T/failed\" ]; then : > \"$T/failed\"; exit {d}; fi\n", .{row.exit}));
        var res = try rig.install(gpa);
        defer res.deinit(gpa);
        try testing.expectEqual(row.outcome, res.outcome);
        try testing.expectEqual(row.reason, res.reason.?);
        try expectTold(&rig, &res);
        var named_buf: [64]u8 = undefined;
        try testing.expectEqualStrings("0.1.4", try unitNames(&rig, &named_buf));
        try rig.expectNone(kept_path);
    }
}

test "an uninstall after an install that was cut leaves none to end" {
    const gpa = testing.allocator;
    for ([_]bool{ true, false }) |over_ssh| {
        var rig: Rig = undefined;
        try rig.make();
        defer rig.remove();
        try rig.serveRelease("0.1.4", false);
        try rig.onSystemctl("if [ \"$2\" = restart ]; then kill -9 \"$(cat \"$T/script\")\" $PPID; exit 1; fi\n");
        var cut = try rig.install(gpa);
        defer cut.deinit(gpa);
        try testing.expect(cut.outcome != .ok);
        try rig.write(".local/lib/.ravine-before.77", "tried", "left");
        try rig.write(".config/systemd/user", ".ravine-engine.service.tmp.77", "left");
        try rig.write(".local/bin", ".ravine.tmp.77", "left");
        try rig.write(".local/lib/.ravine-beforehand", "tried", "no install's");
        try rig.onSystemctl("");
        try rig.program("uname", "if [ \"$1\" = -m ]; then echo x86_64; else echo Linux; fi\n", .{});
        var before = try rig.check(gpa);
        defer before.deinit(gpa);
        try testing.expect(before.cut_install);
        var res = if (over_ssh) try rig.uninstall(gpa) else try uninstallHere(gpa, rig.home, null);
        defer res.deinit(gpa);
        try testing.expectEqual(UninstallOutcome.ok, res.outcome);
        try rig.expectNone(kept_path);
        try rig.expectNone(kept_path ++ ".77");
        try rig.expectNone(".config/systemd/user/.ravine-engine.service.tmp.77");
        try rig.expectNone(".local/bin/.ravine.tmp.77");
        try rig.expectFile(".local/lib/.ravine-beforehand/tried", "no install's");
        var after = try rig.check(gpa);
        defer after.deinit(gpa);
        try testing.expect(!after.cut_install and after.relation == null);
    }
}

test "a first install that never ran is replaced by the next" {
    const gpa = testing.allocator;
    var rig: Rig = undefined;
    try rig.make();
    defer rig.remove();
    // Cut once its engine was started, which ended.
    try testdir.writeFile(rig.bundle, "ravine-engine", elf ++ "ENDS");
    try rig.onSystemctl("if [ \"$2\" = restart ]; then kill -9 \"$(cat \"$T/script\")\" $PPID; exit 1; fi\n");
    var cut = try rig.install(gpa);
    defer cut.deinit(gpa);
    try testing.expect(cut.outcome != .ok);
    try rig.onSystemctl("");
    try testdir.writeFile(rig.bundle, "ravine-engine", elf ++ "good");
    // The next one is cut too, before its unit is there: the mark holds files alone.
    try rig.program("mv", "case \"$*\" in *service.tmp*) kill -9 \"$(cat '{s}/script')\" $PPID; exit 1 ;; esac\nexec /bin/mv \"$@\"\n", .{rig.td.path()});
    var again = try rig.install(gpa);
    defer again.deinit(gpa);
    try testing.expect(again.outcome != .ok);
    try rig.shell("[ -f \"$HOME/{0s}/tried\" ] && ! [ -e \"$HOME/{0s}/unit\" ] && [ -z \"$(find \"$HOME/{0s}/\" -mindepth 1 -type d)\" ] && [ -z \"$(ls -d \"$HOME/{0s}\".*)\" ]", .{kept_path});
    try rig.program("mv", "exec /bin/mv \"$@\"\n", .{});
    var last = try rig.install(gpa);
    defer last.deinit(gpa);
    try testing.expectEqual(InstallOutcome.ok, last.outcome);
    var named_buf: [64]u8 = undefined;
    var dir_buf: [128]u8 = undefined;
    try rig.expectBundled(try std.fmt.bufPrint(&dir_buf, lib_path ++ "/{s}", .{try unitNames(&rig, &named_buf)}));
    try rig.expectNone(kept_path);
}

test "uninstallServer and uninstallLocal remove only the 3 fixed paths without sudo and keep data dir intact" {
    try testdir.runCasesParallel(3, {}, struct {
        fn run(idx: usize, gpa: std.mem.Allocator, _: void) !void {
            var rig: Rig = undefined;
            try rig.make();
            defer rig.remove();
            try rig.write(data_path, "sentinel.txt", "keep-computers-and-secrets");
            if (idx == 2) {
                // A file of the user's own at ~/.local/bin/ravine is never removed, over SSH or here.
                try rig.write(".local/bin", "ravine", "user-script");
                var over_ssh = try rig.uninstall(gpa);
                defer over_ssh.deinit(gpa);
                var here = try uninstallHere(gpa, rig.home, null);
                defer here.deinit(gpa);
                for ([_]UninstallResult{ over_ssh, here }) |res| {
                    try testing.expectEqual(UninstallOutcome.ok, res.outcome);
                    try testing.expect(!res.removed_bin);
                    try rig.expectPath(data_path, res.kept_data_dir.?);
                }
                return rig.expectFile(bin_path, "user-script");
            }

            var inst = try rig.install(gpa);
            defer inst.deinit(gpa);
            try testing.expectEqual(InstallOutcome.ok, inst.outcome);
            var res = if (idx == 0) try rig.uninstall(gpa) else try uninstallHere(gpa, rig.home, null);
            defer res.deinit(gpa);
            try testing.expectEqual(UninstallOutcome.ok, res.outcome);
            try testing.expect(res.removed_service and res.removed_bin and res.removed_lib);
            try rig.expectPath(data_path, res.kept_data_dir.?);
            for ([_][]const u8{ lib_path, bin_path, unit_path }) |path| try rig.expectNone(path);
            try rig.expectFile(data_path ++ "/sentinel.txt", "keep-computers-and-secrets");
            try testing.expectError(error.NotFound, rig.log("sudo.ran"));
            if (idx == 0) {
                const systemctl = try rig.log("systemctl.log");
                defer testing.allocator.free(systemctl);
                try testing.expect(std.mem.indexOf(u8, systemctl, "--user disable --now ravine-engine.service") != null);
            }
        }
    }.run);
}

test "a data directory in the programs' directory is kept by an uninstall, and never replaced by an install" {
    for ([_][]const u8{ lib_path ++ "/data", lib_path, lib_path ++ "/0.2.0/data" }) |data| for ([_]bool{ true, false }) |over_ssh| {
        var rig: Rig = undefined;
        try rig.make();
        defer rig.remove();
        try rig.write(data, "record", "kept");
        try rig.write(data, "computers", "kept too");
        try rig.write(lib_path ++ "/0.1.0", "ravine-engine", "old");
        try rig.write(lib_path ++ "/.staging-0.2.0-99999999", "ravine", "part");
        var buf: sys.PathBuf = undefined;
        const data_dir = try sys.pathZ(&buf, "{s}/{s}", .{ rig.home, data });

        if (over_ssh) {
            var ran = try installServer(testing.allocator, .{ .ssh_target = "me@gpu-box", .version = "0.2.0", .local_protocol = 9, .bundle_dir = rig.bundle, .ssh_path = rig.ssh, .remote_data_dir = data_dir });
            defer ran.deinit(testing.allocator);
            const replaced = std.mem.indexOf(u8, data, "0.2.0") != null;
            try testing.expectEqual(if (replaced) InstallOutcome.failed else InstallOutcome.ok, ran.outcome);
        }
        var res = if (over_ssh)
            try uninstallServer(testing.allocator, .{ .ssh_target = "me@gpu-box", .ssh_path = rig.ssh, .remote_data_dir = data_dir })
        else
            try uninstallHere(testing.allocator, rig.home, data_dir);
        defer res.deinit(testing.allocator);
        try testing.expectEqual(UninstallOutcome.ok, res.outcome);
        try testing.expect(res.removed_lib);
        try testing.expectEqualStrings(data_dir, res.kept_data_dir.?);
        var path_buf: [256]u8 = undefined;
        try rig.expectFile(try std.fmt.bufPrint(&path_buf, "{s}/record", .{data}), "kept");
        try rig.expectFile(try std.fmt.bufPrint(&path_buf, "{s}/computers", .{data}), "kept too");
        try rig.expectNone(lib_path ++ "/0.1.0");
        try rig.expectNone(lib_path ++ "/.staging-0.2.0-99999999");
    };
}

/// Uninstalls over ssh, or on this machine, the data directory being `data`: what was removed, or
/// null when it was refused.
fn uninstallOf(rig: *const Rig, over_ssh: bool, data: ?[]const u8) !?UninstallResult {
    if (!over_ssh) return uninstallHere(testing.allocator, rig.home, data) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => null,
    };
    var res = try uninstallServer(testing.allocator, .{ .ssh_target = "me@gpu-box", .ssh_path = rig.ssh, .remote_data_dir = data });
    if (res.outcome == .ok) return res;
    res.deinit(testing.allocator);
    return null;
}

test "a data directory reached through the programs' directory keeps the link and what it leads to" {
    for ([_]bool{ true, false }) |over_ssh| {
        var rig: Rig = undefined;
        try rig.make();
        defer rig.remove();
        // Given as a link to a link in the directory of a version, which leads out of it.
        try rig.write("disk", "record", "kept");
        for ([_][]const u8{ "0.1.0", "0.2.0" }) |version| {
            var dir_buf: [64]u8 = undefined;
            try rig.write(try std.fmt.bufPrint(&dir_buf, lib_path ++ "/{s}", .{version}), "ravine-engine", version);
        }
        try rig.link("../../../../disk", lib_path ++ "/0.2.0/data");
        try rig.link(".local/lib/ravine/0.2.0/../0.2.0/data", "short");
        var buf: sys.PathBuf = undefined;
        const data = try sys.pathZ(&buf, "{s}/short", .{rig.home});

        var ran = try installServer(testing.allocator, .{ .ssh_target = "me@gpu-box", .version = "0.2.0", .local_protocol = 9, .bundle_dir = rig.bundle, .ssh_path = rig.ssh, .remote_data_dir = data });
        defer ran.deinit(testing.allocator);
        try testing.expectEqual(InstallOutcome.failed, ran.outcome);
        try rig.expectFile("short/record", "kept");

        var res = (try uninstallOf(&rig, over_ssh, data)).?;
        defer res.deinit(testing.allocator);
        try testing.expect(res.removed_lib);
        try rig.expectFile("short/record", "kept");
        try rig.expectNone(lib_path ++ "/0.1.0");
    }
}

test "an install under way holds no lock of an engine's, and gives its own to nothing it starts" {
    var rig: Rig = undefined;
    try rig.make();
    defer rig.remove();
    // The data directory is the programs' folder, and its engine runs and holds it.
    try rig.write(lib_path, "record", "kept");
    var data_buf: sys.PathBuf = undefined;
    const data = try sys.pathZ(&data_buf, "{s}/" ++ lib_path, .{rig.home});
    const engine = try sys.openDir(data);
    defer sys.close(engine);
    // The restart ends that engine, and starts one that takes the lock as an engine does.
    try rig.onSystemctl(
        \\if (: >&9) 2>/dev/null; then echo inherited >> "$T/systemctl.log"; fi
        \\if [ "$2" = restart ]; then flock -n "$HOME/.local/lib/ravine" true || { echo locked >> "$T/systemctl.log"; exit 1; }; fi
        \\echo ran >> "$T/systemctl.log"
        \\
    );
    var res = try installServer(testing.allocator, .{ .ssh_target = "me@gpu-box", .version = "0.2.0", .local_protocol = 9, .bundle_dir = rig.bundle, .ssh_path = rig.ssh, .remote_data_dir = data });
    defer res.deinit(testing.allocator);
    try testing.expectEqual(InstallOutcome.ok, res.outcome);
    const log = try rig.log("systemctl.log");
    defer testing.allocator.free(log);
    try testing.expect(std.mem.indexOf(u8, log, "ran") != null);
    try testing.expect(std.mem.indexOf(u8, log, "inherited") == null);

    // While the first engine runs, the install waits for nothing: it is the service that is restarted.
    try sys.lockExclusive(engine);
    try rig.onSystemctl("");
    var again = try installServer(testing.allocator, .{ .ssh_target = "me@gpu-box", .version = "0.2.0", .local_protocol = 9, .bundle_dir = rig.bundle, .ssh_path = rig.ssh, .remote_data_dir = data, .replace_same = true, .limits = .{ .finish_ms = 5000 } });
    defer again.deinit(testing.allocator);
    try testing.expectEqual(InstallOutcome.ok, again.outcome);
    try rig.expectFile(lib_path ++ "/record", "kept");
}

test "an uninstall that cannot tell where the data is removes nothing" {
    for ([_]bool{ true, false }) |over_ssh| {
        var rig: Rig = undefined;
        try rig.make();
        defer rig.remove();
        try rig.write(lib_path ++ "/data", "record", "kept");
        try rig.write(lib_path ++ "/0.2.0", "ravine-engine", "running");
        try rig.write(".config/systemd/user", "ravine-engine.service", "unit");
        // The way to it goes through a directory this user cannot look in.
        try rig.mkdirs("locked");
        try rig.link("../.local/lib/ravine/data", "locked/data");
        var locked_buf: sys.PathBuf = undefined;
        const locked = try sys.pathZ(&locked_buf, "{s}/locked", .{rig.home});
        try sys.chmod(locked, 0);
        defer sys.chmod(locked, 0o700) catch {};
        var buf: sys.PathBuf = undefined;
        var res = try uninstallOf(&rig, over_ssh, try sys.pathZ(&buf, "{s}/data", .{locked}));
        defer if (res) |*r| r.deinit(testing.allocator);
        try rig.expectFile(lib_path ++ "/data/record", "kept");
        // Root looks everywhere.
        if (sys.geteuid() == 0) continue;
        try testing.expect(res == null);
        try rig.expectFile(unit_path, "unit");
        try rig.expectFile(lib_path ++ "/0.2.0/ravine-engine", "running");
    }
}

test "a data directory whose real path is longer than a path here is kept" {
    // A Mac makes no directory whose real path is that long.
    if (comptime sys.is_darwin) return error.SkipZigTest;
    for ([_]bool{ true, false }) |over_ssh| {
        var rig: Rig = undefined;
        try rig.make();
        defer rig.remove();
        // `~/.local/lib` leads so deep that the programs' directory is within the longest path, and
        // the data in it is not.
        const part: [120]u8 = @splat('d');
        var at_buf: sys.PathBuf = undefined;
        @memcpy(at_buf[0..rig.home.len], rig.home);
        var len = rig.home.len;
        while (len + 1 + part.len < sys.path_max - 40) {
            at_buf[len] = '/';
            @memcpy(at_buf[len + 1 ..][0..part.len], &part);
            len += 1 + part.len;
            at_buf[len] = 0;
            try sys.mkdirPrivate(at_buf[0..len :0]);
        }
        try rig.mkdirs(".local");
        try rig.link(at_buf[0..len :0], ".local/lib");
        const name: [250]u8 = @splat('n');
        try rig.write(lib_path ++ "/" ++ name, "record", "kept");
        try rig.write(lib_path ++ "/0.2.0", "ravine-engine", "old");
        try rig.link(".local/lib/ravine/" ++ name, "data");
        var buf: sys.PathBuf = undefined;
        var res = try uninstallOf(&rig, over_ssh, try sys.pathZ(&buf, "{s}/data", .{rig.home}));
        defer if (res) |*r| r.deinit(testing.allocator);
        try rig.expectFile("data/record", "kept");
    }
}

/// What a user's systemd answers of the service, and whether it can be told to stop it.
const FakeSystemd = struct {
    /// What `show` prints; null when it cannot be asked.
    shown: ?[]const u8,
    /// `disable --now` works: one whose unit has no file fails.
    disables: bool = true,
    /// What `show` prints once `stop` was run.
    stopped: ?[]const u8 = null,

    const inactive = "LoadState=loaded\nActiveState=inactive\n";

    /// The same one for the script, as a program of `rig`.
    fn install(self: FakeSystemd, rig: *const Rig) !void {
        const none = "exit 1";
        var shown_buf: [128]u8 = undefined;
        var stopped_buf: [128]u8 = undefined;
        const shown = if (self.shown) |text| try std.fmt.bufPrint(&shown_buf, "printf '%s' '{s}'", .{text}) else none;
        const stopped = if (self.stopped) |text| try std.fmt.bufPrint(&stopped_buf, "printf '%s' '{s}'", .{text}) else shown;
        try rig.program("systemctl", "case \"$*\" in\n*\" disable \"*) exit {d} ;;\n*\" stop \"*) touch '{s}/stopped' ;;\n*\" show \"*) if [ -e '{s}/stopped' ]; then {s}; else {s}; fi ;;\n*is-active*) exit 1 ;;\nesac\n", .{ @intFromBool(!self.disables), rig.td.path(), rig.td.path(), stopped, shown });
    }

    var now: FakeSystemd = undefined;
    var was_stopped: bool = false;
    /// It was asked to stop or disable anything.
    var told: bool = false;

    fn run(words: []const [:0]const u8, _: []u8) ?[]const u8 {
        if (!std.mem.eql(u8, words[2], "show")) told = true;
        if (std.mem.eql(u8, words[2], "disable")) return if (now.disables) "" else null;
        if (std.mem.eql(u8, words[2], "stop")) was_stopped = true;
        if (std.mem.eql(u8, words[2], "show")) return if (was_stopped) now.stopped orelse now.shown else now.shown;
        return "";
    }
};

/// A program at `path`, started as `called`, that hides what it runs from its own user, as the engine
/// does, and stays until it is killed.
fn startHidden(path: [:0]const u8, called: [:0]const u8) !proc.Pid {
    const linux = std.os.linux;
    const ready = try sys.pipe();
    defer sys.close(ready[0]);
    // A copy of a program of the system, made not to be dumped once it runs.
    const from = try sys.readFileAlloc(testing.allocator, "/usr/bin/perl", 32 << 20);
    defer testing.allocator.free(from);
    try testdir.writeFile(std.fs.path.dirnamePosix(path).?, std.fs.path.basenamePosix(path), from);
    try sys.chmod(path, 0o700);
    var code_buf: [128]u8 = undefined;
    const code = try std.fmt.bufPrintSentinel(&code_buf, "syscall({d}, {d}, 0, 0, 0, 0); $| = 1; print 'x'; sleep 60", .{ @backingInt(linux.SYS.prctl), @backingInt(linux.PR.SET_DUMPABLE) }, 0);
    const pid = try proc.spawn(.{ .path = path, .argv = &[_:null]?[*:0]const u8{ called.ptr, "-e", code.ptr }, .stdin = .dev_null, .stdout = .{ .fd = ready[1] }, .stderr = .dev_null });
    sys.close(ready[1]);
    var one: [1]u8 = undefined;
    try testing.expectEqual(@as(usize, 1), try sys.readFull(ready[0], &one));
    return pid;
}

test "with no systemd to ask, an engine of the programs' folder is found by its process, and named" {
    // The processes are read from `/proc`.
    if (comptime sys.is_darwin) return error.SkipZigTest;
    for ([_]bool{ true, false }) |ours| for ([_]bool{ true, false }) |over_ssh| {
        var rig: Rig = undefined;
        try rig.make();
        defer rig.remove();
        try rig.write(lib_path ++ "/0.2.0", "ravine-engine", "program");
        try rig.mkdirs("elsewhere");
        // The way it was started goes through a link.
        try rig.link(".local/lib/ravine", "programs");
        var path_buf: sys.PathBuf = undefined;
        const path = try sys.pathZ(&path_buf, "{s}/{s}/ravine-engine", .{ rig.home, if (ours) "programs/0.2.0" else "elsewhere" });
        const pid = try startHidden(path, path);
        var runs = true;
        defer if (runs) {
            _ = c.kill(pid, c.SIG.KILL);
            _ = proc.wait(pid);
        };
        const none: FakeSystemd = .{ .shown = null, .disables = false };
        try none.install(&rig);
        FakeSystemd.now = none;
        FakeSystemd.was_stopped = false;
        for (0..2) |_| {
            var res = if (over_ssh) try rig.uninstall(testing.allocator) else try uninstallLocalWith(testing.allocator, rig.home, null, FakeSystemd.run);
            defer res.deinit(testing.allocator);
            if (!ours or !runs) {
                try testing.expectEqual(UninstallOutcome.ok, res.outcome);
                try rig.expectNone(lib_path);
                break;
            }
            try testing.expectEqual(UninstallOutcome.failed, res.outcome);
            var want_buf: [32]u8 = undefined;
            try testing.expect(std.mem.indexOf(u8, res.detail.?, try std.fmt.bufPrint(&want_buf, "kill {d}", .{pid})) != null);
            // With no memory at any point, what is held is freed, and once.
            if (!over_ssh) {
                for (0..64) |fail_index| {
                    var failing: testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = fail_index });
                    if (uninstallLocalWith(failing.allocator(), rig.home, null, FakeSystemd.run)) |got| {
                        var whole = got;
                        whole.deinit(failing.allocator());
                        try testing.expect(!failing.has_induced_failure);
                    } else |err| try testing.expectEqual(error.OutOfMemory, err);
                    try testing.expectEqual(failing.allocations, failing.deallocations);
                    if (!failing.has_induced_failure) break;
                } else return error.TestUnexpectedResult;
            }
            _ = c.kill(pid, c.SIG.KILL);
            _ = proc.wait(pid);
            runs = false;
        }
    };
}

test "with no systemd to ask, an engine that may be another's is not called this one's, and one that ended is none" {
    // The processes are read from `/proc`.
    if (comptime sys.is_darwin) return error.SkipZigTest;
    for ([_]bool{ true, false }) |over_ssh| {
        var rig: Rig = undefined;
        try rig.make();
        defer rig.remove();
        try rig.write(lib_path ++ "/0.2.0", "ravine-engine", "program");
        try rig.mkdirs("elsewhere");
        const none: FakeSystemd = .{ .shown = null, .disables = false };
        try none.install(&rig);
        FakeSystemd.now = none;
        FakeSystemd.was_stopped = false;
        var path_buf: sys.PathBuf = undefined;
        const pid = try startHidden(try sys.pathZ(&path_buf, "{s}/elsewhere/ravine-engine", .{rig.home}), "./ravine-engine");
        var collected = false;
        defer if (!collected) {
            _ = c.kill(pid, c.SIG.KILL);
            _ = proc.wait(pid);
        };
        for ([_]bool{ true, false }) |runs| {
            if (!runs) {
                // It ends, and nothing collects it yet.
                _ = c.kill(pid, c.SIG.KILL);
                var info: [128]u8 align(8) = undefined;
                const linux = std.os.linux;
                try testing.expectEqual(@as(usize, 0), linux.syscall5(.waitid, @backingInt(linux.P.PID), @intCast(pid), @intFromPtr(&info), linux.W.EXITED | linux.W.NOWAIT, 0));
            }
            var res = if (over_ssh) try rig.uninstall(testing.allocator) else try uninstallLocalWith(testing.allocator, rig.home, null, FakeSystemd.run);
            defer res.deinit(testing.allocator);
            if (runs) {
                try testing.expectEqual(UninstallOutcome.failed, res.outcome);
                var want_buf: [96]u8 = undefined;
                const want = try std.fmt.bufPrint(&want_buf, "a ravine-engine runs as process {d}; if it is this install's, stop it", .{pid});
                try testing.expect(std.mem.indexOf(u8, res.detail.?, want) != null);
                try testing.expect(std.mem.indexOf(u8, res.detail.?, "still running") == null);
            } else {
                try testing.expectEqual(UninstallOutcome.ok, res.outcome);
                try rig.expectNone(lib_path);
            }
        }
        _ = proc.wait(pid);
        collected = true;
    }
}

test "an uninstall that cannot be done stops no engine first" {
    // The data cannot be opened, or on a server, flock is not there or does not work.
    for ([_]enum { data, flock }{ .data, .flock }) |lacks| for ([_]bool{ true, false }) |over_ssh| {
        if (lacks == .flock and !over_ssh) continue;
        // Root opens everything.
        if (lacks == .data and sys.geteuid() == 0) continue;
        var rig: Rig = undefined;
        try rig.make();
        defer rig.remove();
        try rig.write(lib_path ++ "/0.2.0", "ravine-engine", "running");
        try rig.write(data_path, "record", "kept");
        var data_buf: sys.PathBuf = undefined;
        const data = try sys.pathZ(&data_buf, "{s}/{s}", .{ rig.home, data_path });
        if (lacks == .flock) try rig.program("flock", "exit 127\n", .{}) else try sys.chmod(data, 0);
        defer sys.chmod(data, 0o700) catch {};
        FakeSystemd.now = .{ .shown = FakeSystemd.inactive };
        FakeSystemd.told = false;
        if (over_ssh) {
            var res = try rig.uninstall(testing.allocator);
            defer res.deinit(testing.allocator);
            try testing.expectEqual(UninstallOutcome.failed, res.outcome);
            try testing.expect(std.mem.indexOf(u8, res.detail.?, if (lacks == .flock) "util-linux" else data) != null);
            try testing.expectError(error.NotFound, rig.log("systemctl.log"));
        } else {
            try testing.expectError(error.EngineUnknown, uninstallLocalWith(testing.allocator, rig.home, null, FakeSystemd.run));
            try testing.expect(!FakeSystemd.told);
        }
        try rig.expectFile(lib_path ++ "/0.2.0/ravine-engine", "running");
    };
}

test "an uninstall goes on only when the engine is known to be stopped, and says why it does not" {
    const Case = struct { systemd: FakeSystemd, err: ?UninstallError = null, locked: bool = false };
    const cases = [_]Case{
        .{ .systemd = .{ .shown = FakeSystemd.inactive } },
        .{ .systemd = .{ .shown = "ActiveState=failed\nLoadState=loaded\n" } },
        // Never installed, or its unit's file is gone and nothing runs.
        .{ .systemd = .{ .shown = "LoadState=not-found\nActiveState=inactive\n", .disables = false } },
        // Its unit's file is gone and it runs: it can be stopped all the same.
        .{ .systemd = .{ .shown = "LoadState=not-found\nActiveState=active\n", .disables = false, .stopped = "LoadState=not-found\nActiveState=inactive\n" } },
        .{ .systemd = .{ .shown = "LoadState=loaded\nActiveState=active\n", .disables = false }, .err = error.EngineRunning },
        .{ .systemd = .{ .shown = "LoadState=loaded\nActiveState=deactivating\n" }, .err = error.EngineRunning },
        // Between a crash and its next start.
        .{ .systemd = .{ .shown = "LoadState=loaded\nActiveState=activating\n" }, .err = error.EngineRunning },
        // The user's bus is not there. On Linux the processes tell; a Mac has no list of them to read.
        .{ .systemd = .{ .shown = null, .disables = false }, .err = if (sys.is_darwin) error.EngineUnknown else null },
        .{ .systemd = .{ .shown = "" }, .err = if (sys.is_darwin) error.EngineUnknown else null },
        .{ .systemd = .{ .shown = null, .disables = false }, .err = if (sys.is_darwin) error.EngineUnknown else error.EngineRunning, .locked = true },
        // An engine that systemd did not start.
        .{ .systemd = .{ .shown = FakeSystemd.inactive }, .err = error.EngineRunning, .locked = true },
    };
    for (cases) |case| for ([_]bool{ true, false }) |over_ssh| {
        var rig: Rig = undefined;
        try rig.make();
        defer rig.remove();
        try rig.write(lib_path ++ "/0.2.0", "ravine-engine", "running");
        try rig.write(".config/systemd/user", "ravine-engine.service", "unit");
        try rig.write(data_path, "record", "kept");
        var data_buf: sys.PathBuf = undefined;
        const engine = try sys.openDir(try sys.pathZ(&data_buf, "{s}/{s}", .{ rig.home, data_path }));
        defer sys.close(engine);
        if (case.locked) try sys.lockExclusive(engine);
        try case.systemd.install(&rig);
        FakeSystemd.now = case.systemd;
        FakeSystemd.was_stopped = false;

        if (over_ssh) {
            var res = try rig.uninstall(testing.allocator);
            defer res.deinit(testing.allocator);
            try testing.expectEqual(if (case.err == null) UninstallOutcome.ok else .failed, res.outcome);
            try testing.expectEqual(case.err == null, res.detail == null);
            if (case.err) |err| try testing.expect(std.mem.indexOf(u8, res.detail.?, if (err == error.EngineRunning) "still running" else "could not be told") != null);
        } else if (case.err) |err| {
            try testing.expectError(err, uninstallLocalWith(testing.allocator, rig.home, null, FakeSystemd.run));
        } else {
            var res = try uninstallLocalWith(testing.allocator, rig.home, null, FakeSystemd.run);
            res.deinit(testing.allocator);
        }
        try rig.expectFile(data_path ++ "/record", "kept");
        if (case.err == null) {
            try rig.expectNone(unit_path);
            try rig.expectNone(lib_path);
        } else {
            try rig.expectFile(unit_path, "unit");
            try rig.expectFile(lib_path ++ "/0.2.0/ravine-engine", "running");
        }
    };
}

test "a link to the programs written with more slashes is Ravine's own all the same" {
    // As an install wrote it for a server whose home is `/`.
    for (0..2) |how| {
        var rig: Rig = undefined;
        try rig.make();
        defer rig.remove();
        try rig.write(lib_path ++ "/0.1.0", "ravine-engine", "old");
        try rig.mkdirs(".local/bin");
        var buf: sys.PathBuf = undefined;
        try rig.link(try sys.pathZ(&buf, "{s}///.local/lib//ravine/0.1.0/ravine", .{rig.home}), bin_path);
        if (how == 0) {
            var res = try rig.install(testing.allocator);
            defer res.deinit(testing.allocator);
            try testing.expectEqual(InstallOutcome.ok, res.outcome);
            var link_buf: [sys.path_max]u8 = undefined;
            try rig.expectPath(lib_path ++ "/0.2.0/ravine", try rig.linkAt(bin_path, &link_buf));
            try testing.expectEqual(@as(c_int, 0), c.unlink(try sys.pathZ(&buf, "{s}/{s}", .{ rig.home, bin_path })));
            try rig.link(try sys.pathZ(&buf, "{s}//.local/lib/ravine/0.2.0/ravine", .{rig.home}), bin_path);
        }
        var res = if (how == 0) try rig.uninstall(testing.allocator) else try uninstallHere(testing.allocator, rig.home, null);
        defer res.deinit(testing.allocator);
        try testing.expect(res.removed_bin);
        try rig.expectNone(bin_path);
    }
}

test "an uninstall that was cut is finished by the next one, wherever it was cut" {
    // A version's folder keeps its engine for as long as it keeps anything of an install.
    const order = std.mem.indexOf(u8, script_head, "take_files() {").?;
    const line = script_head[order..][0..std.mem.indexOf(u8, script_head[order..], "; do").?];
    try testing.expect(std.mem.endsWith(u8, line, " ravine-engine"));
    try testing.expectEqualStrings("ravine-engine", install_files[install_files.len - 1]);
    var files = std.mem.tokenizeScalar(u8, line[std.mem.indexOf(u8, line, " in ").? + 4 ..], ' ');
    for (install_files) |file| try testing.expectEqualStrings(file, files.next().?);

    for (0..install_files.len + 1) |cut| for ([_]bool{ true, false }) |over_ssh| {
        var rig: Rig = undefined;
        try rig.make();
        defer rig.remove();
        try rig.mkdirs(lib_path ++ "/0.2.0");
        for (install_files[cut..]) |file| try rig.write(lib_path ++ "/0.2.0", file, "program");
        // Empty too, and no version.
        try rig.mkdirs(lib_path ++ "/notes");
        var res = if (over_ssh) try rig.uninstall(testing.allocator) else try uninstallHere(testing.allocator, rig.home, null);
        defer res.deinit(testing.allocator);
        try testing.expect(res.removed_lib);
        try rig.expectNone(lib_path ++ "/0.2.0");
        var buf: sys.PathBuf = undefined;
        _ = try sys.stat(try sys.pathZ(&buf, "{s}/" ++ lib_path ++ "/notes", .{rig.home}));
    };
}

test "a data directory reached through Ravine's own link or unit keeps them" {
    for ([_][]const u8{ bin_path, unit_path }) |at| for ([_]bool{ true, false }) |over_ssh| {
        var rig: Rig = undefined;
        try rig.make();
        defer rig.remove();
        // The directory the path is in is a link too.
        try rig.mkdirs(".local/lib");
        try rig.mkdirs("real");
        try rig.mkdirs(".config/systemd");
        try rig.link("../real", ".local/bin");
        try rig.link("../../real", ".config/systemd/user");
        try rig.write(lib_path ++ "/store", "record", "kept");
        try rig.write(lib_path ++ "/0.1.0", "ravine-engine", "old");
        var store_buf: sys.PathBuf = undefined;
        try rig.link(try sys.pathZ(&store_buf, "{s}/" ++ lib_path ++ "/store", .{rig.home}), at);
        var buf: sys.PathBuf = undefined;
        const data = try sys.pathZ(&buf, "{s}/{s}", .{ rig.home, at });

        var ran = try installServer(testing.allocator, .{ .ssh_target = "me@gpu-box", .version = "0.2.0", .local_protocol = 9, .bundle_dir = rig.bundle, .ssh_path = rig.ssh, .remote_data_dir = data });
        defer ran.deinit(testing.allocator);
        try testing.expectEqual(InstallOutcome.failed, ran.outcome);
        try testing.expectEqualStrings("kept", blk: {
            var file_buf: sys.PathBuf = undefined;
            const got = try sys.readFileAlloc(testing.allocator, try sys.pathZ(&file_buf, "{s}/record", .{data}), 16);
            defer testing.allocator.free(got);
            break :blk if (std.mem.eql(u8, got, "kept")) "kept" else "lost";
        });

        var res = (try uninstallOf(&rig, over_ssh, data)).?;
        defer res.deinit(testing.allocator);
        try testing.expect(!res.removed_bin and !res.removed_service and res.removed_lib);
        var file_buf: sys.PathBuf = undefined;
        _ = try sys.stat(try sys.pathZ(&file_buf, "{s}/record", .{data}));
        try rig.expectNone(lib_path ++ "/0.1.0");
    };
}

/// A process that has ended, for the name of what an install left.
fn goneProcess() proc.Pid {
    const gone = proc.forkChild();
    if (gone == 0) c._exit(0);
    _ = proc.wait(gone);
    return gone;
}

test "what an install cut short left is removed by the next one and by an uninstall, and nothing that only looks like it" {
    const gone = goneProcess();
    for (0..3) |how| {
        var rig: Rig = undefined;
        try rig.make();
        defer rig.remove();
        const Dir = struct { name: []const u8, pid: ?proc.Pid = null, file: ?[]const u8 = "ravine", goes: bool = false };
        const dirs = [_]Dir{
            .{ .name = ".staging-0.1.0-", .pid = gone, .goes = true },
            .{ .name = ".staging-1.0.0-rc.1-", .pid = gone, .file = null, .goes = true },
            .{ .name = ".old-0.2.0-", .pid = gone, .file = "vmlinux", .goes = true },
            .{ .name = ".ready-0.2.0-", .pid = gone, .goes = true },
            .{ .name = ".gone-0.2.0-", .pid = gone, .file = "vmlinux", .goes = true },
            // One that runs.
            .{ .name = ".staging-0.3.0-", .pid = c.getpid() },
            // A name of no version, or of no process.
            .{ .name = ".staging-data" },
            .{ .name = ".old-data" },
            .{ .name = ".old-0.1.0" },
            .{ .name = ".staging-0.1.0-12x" },
            .{ .name = ".staging--", .pid = gone },
            .{ .name = ".staging-..-", .pid = gone },
            // What no install puts there.
            .{ .name = ".staging-data-", .pid = gone, .file = "LAYOUT" },
        };
        var names: [dirs.len][64]u8 = undefined;
        var paths: [dirs.len][]const u8 = undefined;
        for (dirs, &names, &paths) |dir, *buf, *path| {
            path.* = "";
            // An uninstall does not go on beside a process that may be an install.
            if (how > 0 and dir.pid == c.getpid()) continue;
            path.* = if (dir.pid) |pid| try std.fmt.bufPrint(buf, lib_path ++ "/{s}{d}", .{ dir.name, pid }) else try std.fmt.bufPrint(buf, lib_path ++ "/{s}", .{dir.name});
            try rig.mkdirs(path.*);
            if (dir.file) |file| try rig.write(path.*, file, "part");
        }
        // A link with such a name, to a directory with nothing else in it.
        try rig.write("elsewhere", "ravine", "part");
        var link_buf: [64]u8 = undefined;
        const link = try std.fmt.bufPrint(&link_buf, lib_path ++ "/.old-0.4.0-{d}", .{gone});
        try rig.link("../../../elsewhere", link);

        if (how == 0) {
            var res = try rig.install(testing.allocator);
            defer res.deinit(testing.allocator);
            try testing.expectEqual(InstallOutcome.ok, res.outcome);
        } else {
            var res = if (how == 1) try rig.uninstall(testing.allocator) else try uninstallHere(testing.allocator, rig.home, null);
            defer res.deinit(testing.allocator);
            try testing.expectEqual(UninstallOutcome.ok, res.outcome);
        }
        for (dirs, paths) |dir, path| {
            if (path.len == 0) continue;
            var buf: sys.PathBuf = undefined;
            const there = if (sys.stat(try sys.pathZ(&buf, "{s}/{s}", .{ rig.home, path }))) |_| true else |err| switch (err) {
                error.NotFound => false,
                else => return err,
            };
            testing.expectEqual(!dir.goes, there) catch |err| {
                std.debug.print("{d}: {s}\n", .{ how, path });
                return err;
            };
        }
        try rig.expectFile("elsewhere/ravine", "part");
    }
}

test "a data directory named as an install names what it leaves is kept" {
    const gone = goneProcess();
    for (0..3) |how| for ([_][]const u8{ ".staging-data", ".old-data", ".staging-0.1.0-", ".old-0.1.0-" }) |name| {
        var rig: Rig = undefined;
        try rig.make();
        defer rig.remove();
        var name_buf: [64]u8 = undefined;
        const at = if (std.mem.endsWith(u8, name, "-")) try std.fmt.bufPrint(&name_buf, lib_path ++ "/{s}{d}", .{ name, gone }) else try std.fmt.bufPrint(&name_buf, lib_path ++ "/{s}", .{name});
        try rig.mkdirs(at);
        var buf: sys.PathBuf = undefined;
        const data = try sys.pathZ(&buf, "{s}/{s}", .{ rig.home, at });
        // Empty, as the engine finds it before it first runs; then with a record.
        for ([_]bool{ false, true }) |used| {
            if (used) try rig.write(at, "record", "kept");
            if (how == 0) {
                var res = try installServer(testing.allocator, .{ .ssh_target = "me@gpu-box", .version = "0.2.0", .local_protocol = 9, .bundle_dir = rig.bundle, .ssh_path = rig.ssh, .remote_data_dir = data });
                defer res.deinit(testing.allocator);
                try testing.expectEqual(InstallOutcome.ok, res.outcome);
            } else {
                var res = (try uninstallOf(&rig, how == 1, data)).?;
                res.deinit(testing.allocator);
            }
            _ = try sys.stat(data);
        }
        try rig.write(at, "record", "kept");
    };
}

test "an uninstall leaves what no install put with the programs, whatever the data directory it is given" {
    for ([_]bool{ true, false }) |over_ssh| {
        var rig: Rig = undefined;
        try rig.make();
        defer rig.remove();
        // An engine's data that the uninstall is not told of.
        try rig.write(lib_path ++ "/data", "record", "kept");
        try rig.write(lib_path ++ "/0.2.0/data", "record", "kept too");
        for (payload_files) |payload| try rig.write(lib_path ++ "/0.2.0", payload.name, "program");
        try rig.write(lib_path ++ "/0.1.0", "ravine-engine", "old");
        var res = if (over_ssh) try rig.uninstall(testing.allocator) else try uninstallHere(testing.allocator, rig.home, null);
        defer res.deinit(testing.allocator);
        try testing.expect(res.removed_lib);
        try rig.expectFile(lib_path ++ "/data/record", "kept");
        try rig.expectFile(lib_path ++ "/0.2.0/data/record", "kept too");
        for (payload_files) |payload| {
            var name_buf: [64]u8 = undefined;
            try rig.expectNone(try std.fmt.bufPrint(&name_buf, lib_path ++ "/0.2.0/{s}", .{payload.name}));
        }
        try rig.expectNone(lib_path ++ "/0.1.0");
    }
}

test "the version an older install moved away and never replaced is put back" {
    const gone = goneProcess();
    var rig: Rig = undefined;
    try rig.make();
    defer rig.remove();
    var old_buf: [64]u8 = undefined;
    const old = try std.fmt.bufPrint(&old_buf, lib_path ++ "/.old-0.1.0-{d}", .{gone});
    for (payload_files) |payload| try rig.write(old, payload.name, "0.1.0");
    // An install that ends before it puts anything in place.
    try rig.program("tar", "exit 1\n", .{});
    var cut = try rig.install(testing.allocator);
    defer cut.deinit(testing.allocator);
    try testing.expectEqual(InstallOutcome.failed, cut.outcome);
    try rig.expectFile(lib_path ++ "/0.1.0/ravine-engine", "0.1.0");
    try rig.expectNone(old);
    var tar_buf: sys.PathBuf = undefined;
    try sys.unlink(try sys.pathZ(&tar_buf, "{s}/tar", .{rig.bin}));

    // Where the version is there again, it goes, and it alone: once the new one runs.
    try rig.write(old, "ravine-engine", "0.1.0");
    var ran = try rig.install(testing.allocator);
    defer ran.deinit(testing.allocator);
    try testing.expectEqual(InstallOutcome.ok, ran.outcome);
    try rig.expectNone(old);
    try rig.expectFile(lib_path ++ "/0.1.0/ravine-engine", "0.1.0");
}

const lock_path = ".local/lib/.ravine-install.lock";

/// Has the hashing of an install of `rig` wait for the file `go` beside the home.
fn holdHashing(rig: *const Rig) !void {
    try rig.program("sha256sum", "while [ ! -e '{s}/go' ]; do sleep 0.05; done\nif [ -x /usr/bin/sha256sum ]; then exec /usr/bin/sha256sum \"$@\"; fi\nexec /usr/bin/shasum -a 256 \"$@\"\n", .{rig.td.path()});
}

test "an uninstall is refused while an install that was cut off still finishes, and takes it all once it has" {
    for ([_]bool{ true, false }) |at_lock| for ([_]bool{ true, false }) |over_ssh| {
        var rig: Rig = undefined;
        try rig.make();
        defer rig.remove();
        var body_buf: [1024]u8 = undefined;
        const plain_ssh = rig.ssh;
        var detached_buf: sys.PathBuf = undefined;
        rig.ssh = try remote.writeFakeSsh(rig.td.path(), "ssh-detached", try std.fmt.bufPrint(&body_buf, detached_ssh, .{ rig.home, rig.bin }), &detached_buf);
        try rig.mkdirs(".local/lib");
        var held: ?sys.FileLock = null;
        defer if (held) |*lock| lock.release();
        var lock_buf: sys.PathBuf = undefined;
        if (at_lock) held = try sys.FileLock.acquire(try sys.pathZ(&lock_buf, "{s}/" ++ lock_path, .{rig.home}), false) else try holdHashing(&rig);

        var cut = try installServer(testing.allocator, .{ .ssh_target = "me@gpu-box", .version = "0.2.0", .local_protocol = 9, .bundle_dir = rig.bundle, .ssh_path = rig.ssh, .limits = .{ .finish_ms = 1000 } });
        defer cut.deinit(testing.allocator);
        try testing.expectEqual(InstallOutcome.unfinished, cut.outcome);
        if (at_lock) try waitForLog(&rig, "flock.log", "-w", 1);

        // The lock is another install's in one case; in the other only the staging directory tells.
        rig.ssh = plain_ssh;
        if (over_ssh) {
            var res = try rig.uninstall(testing.allocator);
            defer res.deinit(testing.allocator);
            try testing.expectEqual(UninstallOutcome.failed, res.outcome);
            try testing.expectEqualStrings("An install is still finishing on this server, so nothing was removed. Try again in a few minutes.", res.detail.?);
            try testing.expectEqual(Reason.busy, res.reason.?);
        } else try testing.expect(try uninstallOf(&rig, false, null) == null);
        if (held) |*lock| lock.release();
        held = null;
        try testdir.writeFile(rig.td.path(), "go", "");
        try waitForLog(&rig, "systemctl.log", "restart", 1);
        // It ends once it lets go of the lock.
        var turn = try sys.FileLock.acquire(try sys.pathZ(&lock_buf, "{s}/" ++ lock_path, .{rig.home}), true);
        turn.release();
        try rig.expectBundled(lib_path ++ "/0.2.0");
        var unit_buf: sys.PathBuf = undefined;
        _ = try sys.stat(try sys.pathZ(&unit_buf, "{s}/{s}", .{ rig.home, unit_path }));

        var res = (try uninstallOf(&rig, over_ssh, null)).?;
        defer res.deinit(testing.allocator);
        try testing.expect(res.removed_service and res.removed_bin and res.removed_lib);
        for ([_][]const u8{ lib_path, bin_path, unit_path }) |path| try rig.expectNone(path);
    };
}

test "an install that still waits for its files holds no uninstall up, and leaves nothing once it goes on" {
    // Its files stop before the first one, in the middle of one, or at the last bytes.
    for ([_]enum { hashes, half, last }{ .hashes, .half, .last }) |stops| for ([_]bool{ true, false }) |over_ssh| {
        var rig: Rig = undefined;
        try rig.make();
        defer rig.remove();
        // The stalled one's own upload, by hand: what it is sent waits in a file until `go` is there.
        const upload =
            \\cd '{0s}' || exit 1
            \\(cd bundle && COPYFILE_DISABLE=1 tar -cf ../files.tar ravine ravine-engine ravine-helper libkrun.so gvproxy vmlinux)
            \\hash() {{ if [ -x /usr/bin/sha256sum ]; then /usr/bin/sha256sum "$1"; else /usr/bin/shasum -a 256 "$1"; fi | cut -d' ' -f1; }}
            \\for f in ravine ravine-engine ravine-helper libkrun.so gvproxy vmlinux; do echo "$f $(hash bundle/$f)"; done > hashes
            \\echo END >> hashes
            \\n=$(wc -c < files.tar); case {1s} in half) n=1700 ;; last) n=$((n - 1)) ;; esac
            \\hold() {{ echo held > held.log; while [ ! -e go ]; do sleep 0.05; done; }}
            \\{{ cat script; sleep 0.5
            \\  if [ {1s} = hashes ]; then hold; fi
            \\  cat hashes; sleep 0.5
            \\  if [ {1s} != hashes ]; then head -c $n files.tar; sleep 0.5; hold; tail -c +$((n + 1)) files.tar; else cat files.tar; fi
            \\}} | HOME='{0s}/home' PATH='{0s}/bin:/usr/bin:/bin:/sbin' /bin/sh -s -- 0.2.0 > said 2>/dev/null
            \\echo ended > ended.log
            \\
        ;
        try testdir.writeFile(rig.td.path(), "script", install_script);
        var text_buf: [2048]u8 = undefined;
        var upload_buf: sys.PathBuf = undefined;
        const program = try remote.writeTestExecutable(rig.bin, "upload", try std.fmt.bufPrint(&text_buf, "#!/bin/sh\n" ++ upload, .{ rig.td.path(), @tagName(stops) }), 0o755, &upload_buf);
        const stalled = try proc.spawn(.{ .path = program, .argv = &[_:null]?[*:0]const u8{program.ptr}, .stdin = .dev_null, .stdout = .dev_null, .stderr = .dev_null });
        defer _ = proc.wait(stalled);
        defer testdir.writeFile(rig.td.path(), "go", "") catch {};
        try waitForLog(&rig, "held.log", "held", 1);

        // Another install goes through beside it, and an uninstall takes that one away.
        var res = try rig.install(testing.allocator);
        defer res.deinit(testing.allocator);
        try testing.expectEqual(InstallOutcome.ok, res.outcome);
        var gone = (try uninstallOf(&rig, over_ssh, null)) orelse return error.TestUnexpectedResult;
        defer gone.deinit(testing.allocator);
        try testing.expect(gone.removed_service and gone.removed_bin and gone.removed_lib);

        try testdir.writeFile(rig.td.path(), "go", "");
        try waitForLog(&rig, "ended.log", "ended", 1);
        const said = try rig.log("said");
        defer testing.allocator.free(said);
        try testing.expect(std.mem.indexOf(u8, said, "RAVINE_OK") == null);
        try testing.expect(std.mem.indexOf(u8, said, "RAVINE_ERR an uninstall ran") != null);
        for ([_][]const u8{ lib_path, bin_path, unit_path }) |path| try rig.expectNone(path);
    };
}

test "a link an uninstall takes while an install looks at it is no file in its way" {
    var rig: Rig = undefined;
    try rig.make();
    defer rig.remove();
    var first = try rig.install(testing.allocator);
    first.deinit(testing.allocator);
    // The link goes as it is read, the first time.
    try rig.program("readlink", "if [ \"$1\" = \"$HOME/{s}\" ] && [ ! -L '{s}/went' ]; then mv \"$1\" '{s}/went'; exit 1; fi\nexec /usr/bin/readlink \"$@\"\n", .{ bin_path, rig.td.path(), rig.td.path() });
    var res = try rig.install(testing.allocator);
    defer res.deinit(testing.allocator);
    try testing.expectEqual(InstallOutcome.ok, res.outcome);
    var went_buf: sys.PathBuf = undefined;
    _ = try sys.stat(try sys.pathZ(&went_buf, "{s}/went", .{rig.td.path()}));
}

test "an install that comes during an uninstall waits for its end, and puts back nothing it took" {
    var rig: Rig = undefined;
    try rig.make();
    defer rig.remove();
    var first = try rig.install(testing.allocator);
    first.deinit(testing.allocator);
    try rig.onSystemctl("if [ \"$2\" = disable ]; then while [ ! -e \"$T/go\" ]; do sleep 0.05; done; fi\n");
    const Side = struct {
        fn uninstall(r: *const Rig, outcome: *?UninstallOutcome) void {
            var res = r.uninstall(testing.allocator) catch return;
            outcome.* = res.outcome;
            res.deinit(testing.allocator);
        }
        fn install(r: *const Rig, reason: *?Reason) void {
            var res = r.reinstall(testing.allocator) catch return;
            reason.* = res.reason;
            res.deinit(testing.allocator);
        }
    };
    var uninstalled: ?UninstallOutcome = null;
    var installed: ?Reason = null;
    const leaving = try std.Thread.spawn(.{}, Side.uninstall, .{ &rig, &uninstalled });
    try waitForLog(&rig, "systemctl.log", "disable", 1);
    const coming = try std.Thread.spawn(.{}, Side.install, .{ &rig, &installed });
    try waitForLog(&rig, "flock.log", "-w", 2);
    try testdir.writeFile(rig.td.path(), "go", "");
    leaving.join();
    coming.join();
    try testing.expectEqual(UninstallOutcome.ok, uninstalled.?);
    try testing.expectEqual(Reason.changed_meanwhile, installed.?);
    for ([_][]const u8{ lib_path, bin_path, unit_path }) |path| try rig.expectNone(path);
    // Asked again, it finds a server with none, and is whole.
    var after = try rig.install(testing.allocator);
    defer after.deinit(testing.allocator);
    try testing.expectEqual(InstallOutcome.ok, after.outcome);
    try rig.expectBundled(lib_path ++ "/0.2.0");
    var buf: sys.PathBuf = undefined;
    for ([_][]const u8{ bin_path, unit_path }) |path| _ = try sys.stat(try sys.pathZ(&buf, "{s}/{s}", .{ rig.home, path }));
}

test "an uninstall that began where nothing was installed leaves an install that came meanwhile" {
    const Comes = struct {
        var rig: *const Rig = undefined;
        var at: []const u8 = "";

        /// A systemd that a whole install comes by when it is asked for `at`.
        fn run(words: []const [:0]const u8, _: []u8) ?[]const u8 {
            if (std.mem.eql(u8, words[2], at)) {
                var res = rig.install(testing.allocator) catch return null;
                res.deinit(testing.allocator);
            }
            return FakeSystemd.inactive;
        }
    };
    // Before the engine is stopped, none is: the install's own runs by then.
    {
        var rig: Rig = undefined;
        try rig.make();
        defer rig.remove();
        try rig.write(data_path, "record", "kept");
        try rig.program("flock", "mkdir -p \"$HOME/{s}/0.2.0\"\n", .{lib_path});
        var res = try rig.uninstall(testing.allocator);
        defer res.deinit(testing.allocator);
        try testing.expectEqual(UninstallOutcome.failed, res.outcome);
        try testing.expectError(error.NotFound, rig.log("systemctl.log"));
    }
    for ([_][:0]const u8{ "show", "daemon-reload" }) |at| for ([_]bool{ true, false }) |over_ssh| {
        var rig: Rig = undefined;
        try rig.make();
        defer rig.remove();
        if (over_ssh) {
            // What an install puts there, as one that goes through at once.
            try rig.program("systemctl",
                \\case "$*" in
                \\  *" {0s} "*|*" {0s}")
                \\    mkdir -p "$HOME/{1s}/0.2.0" "$HOME/.local/bin" "$HOME/.config/systemd/user"
                \\    for f in ravine ravine-engine vmlinux; do echo new > "$HOME/{1s}/0.2.0/$f"; done
                \\    ln -sfn "$HOME/{1s}/0.2.0/ravine" "$HOME/{2s}"
                \\    echo unit > "$HOME/{3s}" ;;
                \\esac
                \\case "$*" in *" show "*) echo ActiveState=inactive ;; esac
                \\
            , .{ at, lib_path, bin_path, unit_path });
            var res = try rig.uninstall(testing.allocator);
            defer res.deinit(testing.allocator);
            try testing.expectEqual(UninstallOutcome.failed, res.outcome);
            try testing.expect(std.mem.startsWith(u8, res.detail.?, "An install is still finishing on this server"));
        } else {
            Comes.rig = &rig;
            Comes.at = at;
            try testing.expectError(error.InstallRunning, uninstallLocalWith(testing.allocator, rig.home, null, Comes.run));
        }
        var buf: sys.PathBuf = undefined;
        for ([_][]const u8{ lib_path ++ "/0.2.0/ravine", lib_path ++ "/0.2.0/ravine-engine", lib_path ++ "/0.2.0/vmlinux", bin_path, unit_path }) |path| {
            _ = try sys.stat(try sys.pathZ(&buf, "{s}/{s}", .{ rig.home, path }));
        }
    };
}

/// The directory of the programs' one that the unit of `rig` starts its engine from.
fn unitNames(rig: *const Rig, buf: []u8) ![]const u8 {
    var path_buf: sys.PathBuf = undefined;
    const unit = try sys.readFileAlloc(testing.allocator, try sys.pathZ(&path_buf, "{s}/{s}", .{ rig.home, unit_path }), 8192);
    defer testing.allocator.free(unit);
    const start = "ExecStart=%h/" ++ lib_path ++ "/";
    const at = (std.mem.indexOf(u8, unit, start) orelse return error.TestUnexpectedResult) + start.len;
    return std.fmt.bufPrint(buf, "{s}", .{unit[at..std.mem.indexOfScalarPos(u8, unit, at, '/').?]});
}

/// What the `vmlinux` of each copy of 0.2.0 holds, but for the one the unit names, in `out`.
fn keptCopies(rig: *const Rig, out: []u8) ![]const u8 {
    var lib_buf: sys.PathBuf = undefined;
    const names = try sys.listDir(testing.allocator, try sys.pathZ(&lib_buf, "{s}/" ++ lib_path, .{rig.home}));
    defer sys.freeNames(testing.allocator, names);
    var named_buf: [64]u8 = undefined;
    const named = try unitNames(rig, &named_buf);
    var w: std.Io.Writer = .fixed(out);
    for (names) |name| {
        if (std.mem.eql(u8, name, named)) continue;
        const text = try sys.readFileAlloc(testing.allocator, try sys.pathZ(&lib_buf, "{s}/" ++ lib_path ++ "/{s}/vmlinux", .{ rig.home, name }), 64);
        defer testing.allocator.free(text);
        try w.print("{s}\n", .{text});
    }
    return w.buffered();
}

test "reinstalls whose service does not start keep the last copy that ran, and no other" {
    var rig: Rig = undefined;
    try rig.make();
    defer rig.remove();
    // A restart brings the service up when the file `starts` is there.
    try rig.onSystemctl("if [ \"$2\" = restart ] && [ ! -e \"$T/starts\" ]; then rm -f \"$T\"/up.*; echo failed > \"$T/sub\"; exit 0; fi\n");
    var starts_buf: sys.PathBuf = undefined;
    const starts = try sys.pathZ(&starts_buf, "{s}/starts", .{rig.td.path()});
    const Step = struct { file: []const u8, starts: bool = false, recovers: bool = false, kept: []const u8 };
    for ([_]Step{
        .{ .file = "one", .starts = true, .kept = "" },
        .{ .file = "two", .kept = "one\n" },
        .{ .file = "three", .kept = "one\n" },
        .{ .file = "four", .kept = "one\n", .recovers = true },
        // The one before came up by itself after its install gave up on it: it is the last that ran.
        .{ .file = "five", .kept = "four\n" },
        .{ .file = "six", .kept = "four\n" },
        .{ .file = "seven", .starts = true, .kept = "" },
    }) |step| {
        try testdir.writeFile(rig.bundle, "vmlinux", step.file);
        if (step.starts) try testdir.writeFile(rig.td.path(), "starts", "") else try sys.unlink(starts);
        var res = try rig.reinstall(testing.allocator);
        defer res.deinit(testing.allocator);
        try testing.expectEqual(if (step.starts) InstallOutcome.ok else .service_start_failed, res.outcome);
        var named_buf: [64]u8 = undefined;
        var file_buf: [128]u8 = undefined;
        try rig.expectFile(try std.fmt.bufPrint(&file_buf, lib_path ++ "/{s}/vmlinux", .{try unitNames(&rig, &named_buf)}), step.file);
        var out: [256]u8 = undefined;
        try testing.expectEqualStrings(step.kept, try keptCopies(&rig, &out));
        if (step.recovers) try testdir.writeFile(rig.td.path(), "sub", "running\n");
    }
}

test "of two installs of one release that end together, the second waits and finds it there" {
    var rig: Rig = undefined;
    try rig.make();
    defer rig.remove();
    var body_buf: [1024]u8 = undefined;
    rig.ssh = try remote.writeFakeSsh(rig.td.path(), "ssh-detached", try std.fmt.bufPrint(&body_buf, detached_ssh, .{ rig.home, rig.bin }), &rig.ssh_buf);
    // Both have their files before the first of them is put in place.
    try rig.program("sha256sum", "echo hash >> '{0s}/hashed'\nwhile [ ! -e '{0s}/go' ]; do sleep 0.05; done\nif [ -x /usr/bin/sha256sum ]; then exec /usr/bin/sha256sum \"$@\"; fi\nexec /usr/bin/shasum -a 256 \"$@\"\n", .{rig.td.path()});
    const Second = struct {
        fn run(r: *const Rig, outcome: *?InstallOutcome) void {
            var res = r.install(testing.allocator) catch return;
            outcome.* = res.outcome;
            res.deinit(testing.allocator);
        }
    };
    var outcomes: [2]?InstallOutcome = .{ null, null };
    const first = try std.Thread.spawn(.{}, Second.run, .{ &rig, &outcomes[0] });
    const second = try std.Thread.spawn(.{}, Second.run, .{ &rig, &outcomes[1] });
    try waitForLog(&rig, "hashed", "hash", 2);
    try testdir.writeFile(rig.td.path(), "go", "");
    first.join();
    second.join();
    for (outcomes) |outcome| try testing.expectEqual(InstallOutcome.ok, outcome.?);
    // The second finds this release there, by an engine that answers, and does not start it again.
    const systemctl = try rig.log("systemctl.log");
    defer testing.allocator.free(systemctl);
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, systemctl, "restart"));
    var lib_buf: sys.PathBuf = undefined;
    const left = try sys.listDir(testing.allocator, try sys.pathZ(&lib_buf, "{s}/" ++ lib_path, .{rig.home}));
    defer sys.freeNames(testing.allocator, left);
    try testing.expectEqual(@as(usize, 1), left.len);
    try testing.expectEqual(payload_files.len, blk: {
        const files = try sys.listDir(testing.allocator, try sys.pathZ(&lib_buf, "{s}/" ++ lib_path ++ "/0.2.0", .{rig.home}));
        defer sys.freeNames(testing.allocator, files);
        break :blk files.len;
    });
}

test "uninstallServer waits for a service for as long as systemd gives it to stop, and no longer than its own limit" {
    const at = std.mem.indexOf(u8, install_script, "TimeoutStopSec=").? + "TimeoutStopSec=".len;
    const end = std.mem.indexOfScalarPos(u8, install_script, at, '\\').?;
    const stop_ms = try std.fmt.parseInt(u32, install_script[at..end], 10) * 1000;
    const usual: UninstallOptions = .{ .ssh_target = "me@gpu-box" };
    try testing.expect(usual.limit_ms > stop_ms + (@as(u32, usual.connect_timeout_s) + 20) * 1000);

    var rig: Rig = undefined;
    try rig.make();
    defer rig.remove();
    try rig.program("systemctl", "exec sleep 60\n", .{});
    const deadline = try socket.Deadline.afterMs(30_000);
    var res = try uninstallServer(testing.allocator, .{ .ssh_target = "me@gpu-box", .ssh_path = rig.ssh, .limit_ms = 300 });
    defer res.deinit(testing.allocator);
    try testing.expect(!deadline.expired());
    try testing.expectEqual(UninstallOutcome.failed, res.outcome);
}

test "uninstallServer reports the last value the server says of each thing removed" {
    const gpa = testing.allocator;
    var rig: Rig = undefined;
    try rig.make();
    defer rig.remove();
    const body = "cat > /dev/null\nprintf 'DATA=/first\\nREMOVED_SERVICE=1\\nREMOVED_BIN=1\\nREMOVED_LIB=0\\nRAVINE_UNINSTALLED\\nDATA=/last\\nREMOVED_SERVICE=0\\nREMOVED_BIN=\\nREMOVED_LIB=1\\n'";
    rig.ssh = try remote.writeFakeSsh(rig.td.path(), "ssh-twice", body, &rig.ssh_buf);
    var res = try rig.uninstall(gpa);
    defer res.deinit(gpa);
    try testing.expectEqual(UninstallOutcome.ok, res.outcome);
    try testing.expectEqualStrings("/last", res.kept_data_dir.?);
    try testing.expectEqual([3]bool{ false, false, true }, .{ res.removed_service, res.removed_bin, res.removed_lib });
}

test "installServer refuses regular file, foreign symlink, or traversal symlink at ~/.local/bin/ravine without touching bin or lib" {
    try testdir.runCasesParallel(4, {}, struct {
        fn run(idx: usize, gpa: std.mem.Allocator, _: void) !void {
            var rig: Rig = undefined;
            try rig.make();
            defer rig.remove();
            try rig.mkdirs(".local/bin");
            if (idx == 0) {
                // A file of the user's: nothing is installed beside it.
                try rig.write(".local/bin", "ravine", "user-owned-binary");
            } else {
                // A link that is not Ravine's, one that leaves Ravine's directory, and, for contrast,
                // one of an older version.
                const under_home: ?[]const u8 = switch (idx) {
                    1 => null,
                    2 => lib_path ++ "/../../evil",
                    else => lib_path ++ "/0.1.0/ravine",
                };
                var target_buf: sys.PathBuf = undefined;
                const target = if (under_home) |path| try sys.pathZ(&target_buf, "{s}/{s}", .{ rig.home, path }) else "/usr/local/bin/other-ravine";
                try rig.link(target, bin_path);
                if (idx != 3) try rig.write(lib_path ++ "/0.2.0", "sentinel", "original-0.2.0");

                var res = try rig.install(gpa);
                defer res.deinit(gpa);
                if (idx == 3) return testing.expectEqual(InstallOutcome.ok, res.outcome);
                try testing.expectEqual(InstallOutcome.failed, res.outcome);
                try testing.expectEqualStrings("file_in_way", @tagName(res.reason.?));
                try testing.expect(std.mem.startsWith(u8, res.detail.?, "A file that no install of Ravine made is at ~/.local/bin/ravine on this server"));
                var link_buf: [sys.path_max]u8 = undefined;
                try testing.expectEqualStrings(target, try rig.linkAt(bin_path, &link_buf));
                return rig.expectFile(lib_path ++ "/0.2.0/sentinel", "original-0.2.0");
            }
            var res = try rig.install(gpa);
            defer res.deinit(gpa);
            try testing.expectEqual(InstallOutcome.failed, res.outcome);
            try testing.expectEqualStrings("file_in_way", @tagName(res.reason.?));
            try testing.expect(std.mem.startsWith(u8, res.detail.?, "A file that no install of Ravine made is at ~/.local/bin/ravine on this server"));
            try rig.expectFile(bin_path, "user-owned-binary");
            try rig.expectNone(lib_path);
        }
    }.run);
}

test "the scripts name nothing to a person but in a sentence" {
    for ([_][]const u8{ install_script, uninstall_script }) |script| {
        var lines = std.mem.splitScalar(u8, script, '\n');
        while (lines.next()) |line| {
            // What follows is the text itself, quoted once it has a space, or a variable with one.
            for ([_][]const u8{ "stop ", "RAVINE_ERR " }) |says| {
                var from: usize = 0;
                while (std.mem.indexOfPos(u8, line, from, says)) |at| : (from = at + says.len) {
                    const text = line[at + says.len ..];
                    const called = says[0] == 'R' or at == 0 or std.mem.indexOfScalar(u8, " ;", line[at - 1]) != null;
                    if (!called or std.mem.indexOf(u8, line, "# ") != null or std.mem.indexOf(u8, line, "service stop") != null) continue;
                    // The rest of the line is the text.
                    if (text.len > 0 and (text[0] == '"' or text[0] == '%')) break;
                    std.debug.print("{s}\n", .{line});
                    return error.TestUnexpectedResult;
                }
            }
        }
    }
}

test "an install that ends once nobody reads what it says leaves none of its files" {
    const gpa = testing.allocator;
    var rig: Rig = undefined;
    try rig.make();
    defer rig.remove();
    try rig.serveRelease("0.3.0", false);
    // The session's output ends as the server is ready: this machine has seen the newer release, and
    // sends no hashes. What it sends ends a little later, when nobody reads any more. A write then
    // ends the script, as on a server: the programs a test starts ignore that signal otherwise.
    var body_buf: [1024]u8 = undefined;
    var deaf_buf: sys.PathBuf = undefined;
    const ssh = rig.ssh;
    rig.ssh = try remote.writeFakeSsh(rig.td.path(), "ssh-deaf", try std.fmt.bufPrint(&body_buf,
        \\HOME='{0s}'
        \\PATH='{1s}:/usr/bin:/bin:/sbin'
        \\export HOME PATH
        \\shift
        \\{{ {{ cat; sleep 0.3; }} | perl -e '$SIG{{PIPE}} = "DEFAULT"; exec @ARGV' /bin/sh "$@"; echo ended > '{2s}/ended.log'; }} | while IFS= read -r line; do
        \\  printf '%s\n' "$line"
        \\  if [ "$line" = RAVINE_READY ]; then exit; fi
        \\done
    , .{ rig.home, rig.bin, rig.td.path() }), &deaf_buf);
    var res = try rig.install(gpa);
    defer res.deinit(gpa);
    rig.ssh = ssh;
    try testing.expectEqual(Reason.newer_installed, res.reason.?);
    try waitForLog(&rig, "ended.log", "ended", 1);
    try rig.shell("[ \"$(ls -A \"$HOME/" ++ lib_path ++ "\")\" = 0.3.0 ]", .{});
}

test "an install of a user with no home folder, or whose files do not unpack, says so" {
    const gpa = testing.allocator;
    for ([_]enum { no_home, cannot_unpack }{ .no_home, .cannot_unpack }) |what| {
        errdefer std.debug.print("{t}\n", .{what});
        var rig: Rig = undefined;
        try rig.make();
        defer rig.remove();
        switch (what) {
            .no_home => {
                var body_buf: [512]u8 = undefined;
                rig.ssh = try remote.writeFakeSsh(rig.td.path(), "ssh-homeless", try std.fmt.bufPrint(&body_buf, "PATH='{s}:/usr/bin:/bin'\nHOME=\nexport HOME PATH\nshift\nexec /bin/sh \"$@\"", .{rig.bin}), &rig.ssh_buf);
            },
            .cannot_unpack => try rig.program("tar", "cat >/dev/null\nexit 2\n", .{}),
        }
        var res = try rig.install(gpa);
        defer res.deinit(gpa);
        try testing.expectEqual(InstallOutcome.failed, res.outcome);
        try testing.expectEqualStrings(if (what == .no_home) "missing_args" else "tar_failed", @tagName(res.reason.?));
        try testing.expect(std.mem.startsWith(u8, res.detail.?, if (what == .no_home) "The home folder of this user is not known on this server" else "The files could not be unpacked on this server"));
        if (what == .cannot_unpack) continue;
        var gone = try rig.uninstall(gpa);
        defer gone.deinit(gpa);
        try testing.expect(std.mem.startsWith(u8, gone.detail.?, "The home folder of this user is not known on this server"));
    }
}

test "installServer preserves RAVINE_ERR detail received while awaiting RAVINE_READY or RAVINE_STREAM" {
    const cases = [_]struct { body: []const u8, detail: []const u8 }{
        .{ .body = "printf 'RAVINE_ERR missing_args\\n'\nexit 1", .detail = "missing_args" },
        .{
            .body =
            \\printf 'RAVINE_READY\n'
            \\while IFS= read -r line; do
            \\  if [ "$line" = "END" ]; then break; fi
            \\done
            \\printf 'RAVINE_ERR bad_manifest\n'
            \\exit 1
            ,
            .detail = "bad_manifest",
        },
    };
    try testdir.runCasesParallel(cases.len, {}, struct {
        fn run(idx: usize, gpa: std.mem.Allocator, _: void) !void {
            var rig: Rig = undefined;
            try rig.make();
            defer rig.remove();
            rig.ssh = try remote.writeFakeSsh(rig.td.path(), "ssh-err", cases[idx].body, &rig.ssh_buf);
            var res = try rig.install(gpa);
            defer res.deinit(gpa);
            try testing.expectEqual(InstallOutcome.failed, res.outcome);
            try testing.expectEqualStrings(cases[idx].detail, res.detail.?);
        }
    }.run);
}

test "a reason is told in a sentence though the connection was cut before the server's own" {
    const seen = "RAVINE_SEEN no|yes|no|yes||\\n";
    // Up to the files, and from there on.
    const ready = "printf '" ++ seen ++ "RAVINE_READY\\n'\nwhile IFS= read -r line; do if [ \"$line\" = END ]; then break; fi; done\n";
    const sent = ready ++ "printf 'RAVINE_STREAM\\n'\ncat >/dev/null\n";
    const Case = struct { body: []const u8, reason: ?Reason, outcome: InstallOutcome = .failed, says: ?[]const u8 = null };
    const cases = [_]Case{
        .{ .body = "printf 'RAVINE_WHY no_flock\\n'", .reason = .no_flock, .says = "The program flock, of the package util-linux, is missing on this server" },
        .{ .body = "printf 'RAVINE_WHY no_systemd\\n'", .reason = .no_systemd, .says = "The systemd of this user (systemctl --user) does not answer on this server" },
        .{ .body = sent ++ "printf 'RAVINE_WHY wrong_files\\n'", .reason = .wrong_files, .says = "Nothing was installed." },
        .{ .body = sent ++ "printf 'RAVINE_WHY busy\\n'", .reason = .busy, .says = "Another install or uninstall is still finishing on this server." },
        .{ .body = sent ++ "printf '" ++ seen ++ "RAVINE_WHY changed_meanwhile\\n'", .reason = .changed_meanwhile, .says = "Another Mac changed Ravine on this server" },
        .{ .body = sent ++ "printf 'RAVINE_WHY still_starting\\n'", .reason = .still_starting, .says = "it does not answer yet" },
        .{ .body = sent ++ "printf 'RAVINE_SERVICE_FAILED\\nRAVINE_WHY went_back\\n'", .reason = .went_back, .outcome = .service_start_failed, .says = "what ran before runs there again" },
        .{ .body = sent ++ "printf 'RAVINE_SERVICE_FAILED\\nRAVINE_WHY none_runs\\n'", .reason = .none_runs, .outcome = .service_start_failed, .says = "no other release runs there now" },
        // What ran before is put back: before this install begins, as one was cut, or once it failed.
        .{ .body = "printf 'RAVINE_STEP\\n'", .reason = .putting_back, .outcome = .unfinished, .says = "being put back" },
        .{ .body = sent ++ "printf 'RAVINE_PHASE service\\nRAVINE_STEP\\nRAVINE_BACK\\nRAVINE_STEP\\n'", .reason = .putting_back, .outcome = .unfinished, .says = "being put back" },
        // It was, and something else was cut.
        .{ .body = "printf 'RAVINE_STEP\\nRAVINE_BACK\\nRAVINE_STEP\\n" ++ seen ++ "'", .reason = null, .outcome = .unreachable_host },
        .{ .body = sent ++ "printf 'RAVINE_BACK\\nRAVINE_STEP\\n" ++ seen ++ "RAVINE_PHASE service\\n'", .reason = .unfinished, .outcome = .unfinished, .says = unfinished_detail },
        // The second look finds what this machine refuses for another reason than the script, whose
        // sentence is of its own.
        .{ .body = sent ++ "printf 'RAVINE_SEEN yes|yes|no|yes||\\nRAVINE_WHY changed_meanwhile\\nRAVINE_ERR Another Mac.\\n'", .reason = .engine_unknown, .says = "ravine-engine.service runs on this server, and which release it starts could not be read" },
        .{ .body = sent ++ "printf 'RAVINE_SEEN yes|yes|yes|yes|ravine 0.3.0, protocol 9|\\nRAVINE_WHY changed_meanwhile\\nRAVINE_ERR Another Mac.\\n'", .reason = .newer_installed, .says = "the server runs a newer Ravine (0.3.0) than this machine (0.2.0)" },
        // A sentence before a reason is of none, or of another.
        .{ .body = sent ++ "printf 'RAVINE_ERR Another.\\nRAVINE_WHY busy\\n'", .reason = .busy, .says = "Another install or uninstall is still finishing on this server." },
        // A reason this machine does not know keeps the sentence that came with it.
        .{ .body = sent ++ "printf 'RAVINE_SERVICE_FAILED\\nRAVINE_WHY of_later\\nRAVINE_ERR It is Monday.\\n'", .reason = null, .outcome = .service_start_failed, .says = "It is Monday." },
    };
    try testdir.runCasesParallel(cases.len, {}, struct {
        fn run(idx: usize, gpa: std.mem.Allocator, _: void) !void {
            const case = cases[idx];
            errdefer std.debug.print("case {d}: {s}\n", .{ idx, case.body });
            var rig: Rig = undefined;
            try rig.make();
            defer rig.remove();
            var body_buf: [1024]u8 = undefined;
            rig.ssh = try remote.writeFakeSsh(rig.td.path(), "ssh-cut", try std.fmt.bufPrint(&body_buf, "{s}\nexit 255", .{case.body}), &rig.ssh_buf);
            var res = try rig.install(gpa);
            defer res.deinit(gpa);
            try testing.expectEqual(case.outcome, res.outcome);
            try testing.expectEqual(case.reason, res.reason);
            const says = case.says orelse return testing.expectEqual(null, res.detail);
            try testing.expect(std.mem.indexOf(u8, res.detail.?, says) != null);
        }
    }.run);
}

test "a server that goes silent while what ran before is put back says so" {
    const gpa = testing.allocator;
    // The new engine ends, and the restart of the one before takes longer than is waited for: in this
    // install, or in the next one, which has it to do when this one was cut there.
    for ([_]bool{ false, true }) |by_the_next| {
        errdefer std.debug.print("by the next: {}\n", .{by_the_next});
        var rig: Rig = undefined;
        try rig.make();
        defer rig.remove();
        try rig.serveRelease("0.1.4", false);
        try testdir.writeFile(rig.bundle, "ravine-engine", elf ++ "ENDS");
        const hang = "if [ \"$2\" = restart ] && ! grep -q '/0.2.0/' \"$HOME/" ++ unit_path ++ "\"; then {s}; fi\n";
        var lines_buf: [512]u8 = undefined;
        if (by_the_next) {
            try rig.onSystemctl(try std.fmt.bufPrint(&lines_buf, hang, .{"kill -9 \"$(cat \"$T/script\")\"; exit 1"}));
            var cut = try rig.install(gpa);
            defer cut.deinit(gpa);
            try testing.expect(cut.outcome != .ok);
        }
        try rig.onSystemctl(try std.fmt.bufPrint(&lines_buf, hang, .{"/bin/sleep 20"}));
        // As long as the steps before it take on a busy machine.
        var res = try installServer(gpa, .{ .ssh_target = "me@gpu-box", .version = "0.2.0", .local_protocol = 9, .bundle_dir = rig.bundle, .ssh_path = rig.ssh, .limits = .{ .ready_ms = 9000, .finish_ms = 9000 } });
        defer res.deinit(gpa);
        try testing.expectEqual(InstallOutcome.unfinished, res.outcome);
        try testing.expectEqual(Reason.putting_back, res.reason.?);
    }
}

test "what a server says of releases that no script says is no reason and no crash" {
    for ([_]struct { lines: []const u8, reason: ?Reason = null }{
        // This machine finds the first. The second needs another look at the server after the one judged.
        .{ .lines = "RAVINE_WHY newer_installed\\nRAVINE_ERR no" },
        .{ .lines = "RAVINE_WHY changed_meanwhile\\nRAVINE_ERR no" },
        .{ .lines = "RAVINE_SEEN no|yes|no|yes||\\nRAVINE_WHY changed_meanwhile\\nRAVINE_ERR no" },
        .{ .lines = "RAVINE_SEEN no|yes|no|yes||\\nRAVINE_SEEN no|yes|no|yes||\\nRAVINE_WHY changed_meanwhile\\nRAVINE_ERR no", .reason = .changed_meanwhile },
        .{ .lines = "RAVINE_SEEN \\nRAVINE_READY\\nRAVINE_ERR no" },
        .{ .lines = "RAVINE_SEEN yes|yes|yes|yes|ravine 9.9.9\\nRAVINE_READY\\nRAVINE_ERR no" },
        .{ .lines = "RAVINE_WHY \\nRAVINE_WHY gone\\nRAVINE_ERR no" },
    }) |row| {
        errdefer std.debug.print("{s}\n", .{row.lines});
        var rig: Rig = undefined;
        try rig.make();
        defer rig.remove();
        var body_buf: [512]u8 = undefined;
        rig.ssh = try remote.writeFakeSsh(rig.td.path(), "ssh-odd", try std.fmt.bufPrint(&body_buf, "printf '{s}\\n'\ncat >/dev/null\nexit 1", .{row.lines}), &rig.ssh_buf);
        var res = try rig.install(testing.allocator);
        defer res.deinit(testing.allocator);
        try testing.expectEqual(InstallOutcome.failed, res.outcome);
        try testing.expectEqual(row.reason, res.reason);
        try testing.expectEqual(null, res.found_version);
        try testing.expectEqualStrings("no", res.detail.?);
    }
}

test "installServer: a server that stays connected and silent, or only noisy, is left once its time passed" {
    const Case = struct { body: []const u8, limits: InstallLimits, outcome: InstallOutcome = .failed };
    const long = 60_000;
    // What a server that got as far as the files does first.
    const ready = "printf 'RAVINE_READY\\n'\nwhile IFS= read -r line; do if [ \"$line\" = END ]; then break; fi; done\n";
    const stay = "exec sleep 60";
    const cases = [_]Case{
        // Before it is ready, after it is, while the files are sent, and once they are.
        .{ .body = stay, .limits = .{ .ready_ms = 300, .stall_ms = long, .finish_ms = long } },
        .{ .body = "while :; do echo noise; sleep 0.05; done", .limits = .{ .ready_ms = 300, .stall_ms = long, .finish_ms = long } },
        .{ .body = ready ++ stay, .limits = .{ .ready_ms = long, .stall_ms = 300, .finish_ms = long } },
        .{ .body = ready ++ "printf 'RAVINE_STREAM\\n'\n" ++ stay, .limits = .{ .ready_ms = long, .stall_ms = 300, .finish_ms = 300 } },
        .{ .body = ready ++ "printf 'RAVINE_STREAM\\n'\ncat >/dev/null\n" ++ stay, .limits = .{ .ready_ms = long, .stall_ms = long, .finish_ms = 300 }, .outcome = .unfinished },
        // Once they are sent, what is no step of the install renews nothing, nor do steps without end.
        .{ .body = ready ++ "printf 'RAVINE_STREAM\\n'\ncat >/dev/null\nwhile :; do echo noise; sleep 0.05; done", .limits = .{ .ready_ms = long, .stall_ms = long, .finish_ms = 300 }, .outcome = .unfinished },
        .{ .body = ready ++ "printf 'RAVINE_STREAM\\n'\ncat >/dev/null\nwhile :; do echo RAVINE_STEP; sleep 0.02; done", .limits = .{ .ready_ms = long, .stall_ms = long, .finish_ms = 300 }, .outcome = .unfinished },
        // The connection is lost there: ssh ends by itself.
        .{ .body = ready ++ "printf 'RAVINE_STREAM\\n'\ncat >/dev/null\nexit 255", .limits = .{ .ready_ms = long, .stall_ms = long, .finish_ms = long }, .outcome = .unfinished },
        // The session's streams end, and its ssh does not.
        .{ .body = "exec </dev/null >/dev/null\n" ++ stay, .limits = .{ .ready_ms = long, .stall_ms = long, .finish_ms = 300 } },
    };
    try testdir.runCasesParallel(cases.len, {}, struct {
        fn run(idx: usize, gpa: std.mem.Allocator, _: void) !void {
            var rig: Rig = undefined;
            try rig.make();
            defer rig.remove();
            rig.ssh = try remote.writeFakeSsh(rig.td.path(), "ssh-silent", cases[idx].body, &rig.ssh_buf);
            // More than a session's socket holds.
            if (idx == 3) try testdir.writeFile(rig.bundle, "ravine-engine", &@as([2 * 1024 * 1024]u8, @splat('e')));
            const deadline = try socket.Deadline.afterMs(30_000);
            var res = try installServer(gpa, .{ .ssh_target = "me@gpu-box", .version = "0.2.0", .local_protocol = 9, .bundle_dir = rig.bundle, .ssh_path = rig.ssh, .limits = cases[idx].limits });
            defer res.deinit(gpa);
            try testing.expect(!deadline.expired());
            try testing.expectEqual(cases[idx].outcome, res.outcome);
            try testing.expectEqualStrings(if (cases[idx].outcome == .unfinished) unfinished_detail else timed_out_detail, res.detail.?);
        }
    }.run);
}

/// A push whose session is one end of a socket pair, the test holding the other. Every program is
/// one file of `file_size` bytes, and no file of the runtime reads.
const PushRig = struct {
    ours: sys.Fd,
    theirs: sys.Fd,
    file: sys.Fd,
    bundle: Bundle = .{},
    opts: InstallOptions = undefined,
    /// The session is closed at the first report that has sent `leave_at` bytes of `leave_in`.
    leave_in: InstallPhase,
    leave_at: u64,
    runtime_reported: bool = false,

    const file_size = 30;

    /// Fills `rig`, which stays where it is: the push reports to it.
    fn make(rig: *PushRig, td: *const testdir.TestDir, leave_in: InstallPhase, leave_at: u64) !void {
        try testdir.writeFile(td.path(), "payload", &@as([file_size]u8, @splat('p')));
        var path_buf: sys.PathBuf = undefined;
        const file = try sys.open(try sys.pathZ(&path_buf, "{s}/payload", .{td.path()}), .read);
        errdefer sys.close(file);
        var pair: [2]sys.Fd = undefined;
        try testing.expectEqual(@as(c_int, 0), c.socketpair(c.AF.UNIX, c.SOCK.STREAM, 0, &pair));
        for (pair) |fd| {
            socket.noSigpipe(fd);
            socket.makeRoom(fd, 32 * 1024);
        }
        rig.* = .{ .ours = pair[0], .theirs = pair[1], .file = file, .leave_in = leave_in, .leave_at = leave_at };
        for (payload_files, &rig.bundle.files) |payload, *entry| {
            entry.* = .{ .fd = if (payload.phase == .programs) file else -1, .size = file_size, .sha256_hex = @splat('0') };
            rig.bundle.totals.getPtr(payload.phase).* += file_size;
        }
        rig.opts = .{ .ssh_target = "me@gpu-box", .version = "0.2.0", .local_protocol = 9, .bundle_dir = "", .progress_fn = progress, .progress_ctx = rig };
    }

    fn remove(rig: *PushRig) void {
        for ([_]sys.Fd{ rig.ours, rig.theirs, rig.file }) |fd| {
            if (fd >= 0) sys.close(fd);
        }
    }

    fn push(rig: *PushRig) Push {
        return .{ .gpa = testing.allocator, .opts = &rig.opts, .bundle = &rig.bundle, .fd = rig.ours, .deadline = .{ .end_ns = std.math.maxInt(u64) } };
    }

    fn progress(ctx: ?*anyopaque, phase: InstallPhase, sent: u64, _: u64) void {
        const rig: *PushRig = @ptrCast(@alignCast(ctx.?));
        if (phase == .runtime) rig.runtime_reported = true;
        if (phase != rig.leave_in or sent != rig.leave_at or rig.theirs < 0) return;
        sys.close(rig.theirs);
        rig.theirs = -1;
    }
};

test "a push whose session takes no more stops at once, after a file as before the next" {
    var td = try testdir.make();
    defer td.remove();
    var programs: u64 = 0;
    for (payload_files) |payload| programs += if (payload.phase == .programs) PushRig.file_size else 0;
    // The session leaves once the last program is sent, before the zeros that fill its block; then
    // once the runtime is announced, before the header of its first file.
    for ([_]struct { InstallPhase, u64 }{ .{ .programs, programs }, .{ .runtime, 0 } }) |leaves| {
        var rig: PushRig = undefined;
        try rig.make(&td, leaves[0], leaves[1]);
        defer rig.remove();
        var push = rig.push();
        defer push.deinit();
        try push.sendArchive();
        try testing.expect(push.send_failed);
        try testing.expectEqual(leaves[0] == .runtime, rig.runtime_reported);
    }
}

test "a push to a session that takes a little at a time goes on for as long as it takes some" {
    var td = try testdir.make();
    defer td.remove();
    var rig: PushRig = undefined;
    try rig.make(&td, .service, 0);
    defer rig.remove();
    // One buffer takes the session twice the limit, and each part of it a tenth.
    rig.opts.limits.stall_ms = 1000;
    const slow = try std.Thread.spawn(.{}, struct {
        fn read(fd: sys.Fd) void {
            var buf: [8 * 1024]u8 = undefined;
            while ((sys.readSome(fd, &buf) catch 0) > 0) _ = c.poll(&.{}, 0, 100);
        }
    }.read, .{rig.theirs});
    var push = rig.push();
    defer push.deinit();
    try sys.setNonBlocking(rig.ours);
    push.sending = true;
    push.within(rig.opts.limits.stall_ms);
    push.send(&@as([200 * 1024]u8, @splat('b')));
    _ = c.shutdown(rig.ours, c.SHUT.RDWR);
    slow.join();
    try testing.expect(!push.send_failed and !push.reader.timed_out);
}

test "every step an install takes on the server after the files is said, and one that is long is waited for" {
    var rig: Rig = undefined;
    try rig.make();
    defer rig.remove();
    // Each part of the service's start takes most of the limit, and all of them more than it.
    try rig.onSystemctl("case \"$2\" in daemon-reload|enable|restart) sleep 1.2 ;; esac\n");
    var res = try installServer(testing.allocator, .{ .ssh_target = "me@gpu-box", .version = "0.2.0", .local_protocol = 9, .bundle_dir = rig.bundle, .ssh_path = rig.ssh, .limits = .{ .finish_ms = 3000 } });
    defer res.deinit(testing.allocator);
    try testing.expectEqual(InstallOutcome.ok, res.outcome);
}

test "an install whose script said it is done is done, however its connection ends" {
    const talk = "printf 'RAVINE_READY\\n'\nwhile IFS= read -r line; do if [ \"$line\" = END ]; then break; fi; done\nprintf 'RAVINE_STREAM\\n'\ncat >/dev/null\nprintf 'HOME=/home/me\\nDATA=/home/me/data\\nRAVINE_OK\\n'\n";
    for ([_][]const u8{ "exit 0", "exit 255", "kill -9 $$", "exec sleep 60", "exec </dev/null >/dev/null; exec sleep 60" }) |end| {
        var rig: Rig = undefined;
        try rig.make();
        defer rig.remove();
        var body_buf: [512]u8 = undefined;
        rig.ssh = try remote.writeFakeSsh(rig.td.path(), "ssh-done", try std.fmt.bufPrint(&body_buf, "{s}{s}", .{ talk, end }), &rig.ssh_buf);
        const deadline = try socket.Deadline.afterMs(30_000);
        var res = try rig.install(testing.allocator);
        defer res.deinit(testing.allocator);
        try testing.expect(!deadline.expired());
        try testing.expectEqual(InstallOutcome.ok, res.outcome);
        try testing.expectEqualStrings("/home/me/.local/bin/ravine", res.remote_ravine_path.?);
        try testing.expectEqualStrings("/home/me/data", res.remote_data_dir.?);
    }
    // The script says it last.
    const said = std.mem.lastIndexOf(u8, install_script, "RAVINE_OK\\n'").?;
    try testing.expect(std.mem.startsWith(u8, install_script[said..], "RAVINE_OK\\n' \"$HOME_CLEAN\" \"$DATA_DIR\"\n        exit 0\n"));
}

/// An ssh whose command goes on when the ssh itself is ended, as on a server.
const detached_ssh = "HOME='{0s}'\nPATH='{1s}:/usr/bin:/bin:/sbin'\nexport HOME PATH\nshift\nexec 3<&0\n/bin/sh \"$@\" <&3 3<&- &\nexec 3<&-\nwait $!";

/// Waits for the log `name` of `rig` to hold `text` `times` times.
fn waitForLog(rig: *const Rig, name: []const u8, text: []const u8, times: usize) !void {
    const deadline = try socket.Deadline.afterMs(30_000);
    while (!deadline.expired()) : (_ = c.poll(&.{}, 0, 20)) {
        const log = rig.log(name) catch continue;
        defer testing.allocator.free(log);
        if (std.mem.count(u8, log, text) >= times) return;
    }
    return error.TestUnexpectedResult;
}

test "an install its server went silent in still finishes there, and one run again meanwhile is safe" {
    var rig: Rig = undefined;
    try rig.make();
    defer rig.remove();
    var body_buf: [1024]u8 = undefined;
    rig.ssh = try remote.writeFakeSsh(rig.td.path(), "ssh-detached", try std.fmt.bufPrint(&body_buf, detached_ssh, .{ rig.home, rig.bin }), &rig.ssh_buf);
    // The service's restart is held until the test lets it go.
    try rig.onSystemctl("if [ \"$2\" = restart ]; then while [ ! -e \"$T/go\" ]; do sleep 0.05; done; fi\n");
    var first = try installServer(testing.allocator, .{ .ssh_target = "me@gpu-box", .version = "0.2.0", .local_protocol = 9, .bundle_dir = rig.bundle, .ssh_path = rig.ssh, .limits = .{ .finish_ms = 1500 } });
    defer first.deinit(testing.allocator);
    try testing.expectEqual(InstallOutcome.unfinished, first.outcome);
    try testing.expectEqualStrings(unfinished_detail, first.detail.?);
    try waitForLog(&rig, "systemctl.log", "restart", 1);
    try testdir.writeFile(rig.td.path(), "go", "");
    var second = try rig.install(testing.allocator);
    defer second.deinit(testing.allocator);
    try testing.expectEqual(InstallOutcome.ok, second.outcome);
    try rig.expectFile(lib_path ++ "/0.2.0/vmlinux", "FAKE_PAYLOAD_OF_vmlinux_0123456789");
}

test "a push keeps its session's input open while an error line of any length still arrives" {
    var td = try testdir.make();
    defer td.remove();
    var rig: PushRig = undefined;
    try rig.make(&td, .service, 0);
    defer rig.remove();
    const Server = struct {
        input_ended: bool = false,
        failed: bool = false,

        /// Says an error whose line does not end until no input came for a while, or it ended.
        fn run(self: *@This(), fd: sys.Fd) void {
            defer sys.close(fd);
            self.say(fd) catch {
                self.failed = true;
            };
        }

        fn say(self: *@This(), fd: sys.Fd) !void {
            try sys.writeAll(fd, "RAVINE_ERR " ++ @as([5000]u8, @splat('x')));
            var buf: [4096]u8 = undefined;
            while (try socket.pollReadable(fd, 200)) {
                if (try sys.readSome(fd, &buf) > 0) continue;
                self.input_ended = true;
                break;
            }
            try sys.writeAll(fd, "\n");
        }
    };
    var server: Server = .{};
    const thread = try std.Thread.spawn(.{}, Server.run, .{ &server, rig.theirs });
    rig.theirs = -1;
    var push = rig.push();
    defer push.deinit();
    const ran = push.run();
    thread.join();
    try ran;
    try testing.expect(!server.failed);
    try testing.expect(!server.input_ended);
    try testing.expectEqual(4096 - "RAVINE_ERR ".len, push.detail.?.len);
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
    const deadline = try socket.Deadline.afterMs(20_000);
    const first = reader.nextLine(pipe_fds[0], deadline).?;
    try testing.expectEqual(@as(usize, 4096), first.len);
    // The trailing "RAVINE_OK" was part of the overlong line and must have been drained, not returned.
    const second = reader.nextLine(pipe_fds[0], deadline).?;
    try testing.expectEqualStrings("REAL_NEXT", second);
    try testing.expect(reader.nextLine(pipe_fds[0], deadline) == null);
}
