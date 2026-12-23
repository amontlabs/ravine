//! Canonical registry of every file, directory, and Unix socket written by `ravine-helper` or
//! `HelperDriver` inside a data directory or computer folder (`feature-contracts-and-scenarios`).
//!
//! Every emitted artifact is declared here with its kind, writer, consumer, and purpose so an
//! output written by a helper can never silently become a dead orphan that no API read, engine
//! surface, or diagnostic consumer reads. Audited pre-existing orphans are explicitly quarantined
//! under `.orphan_known_gap` with a hard count ceiling so no new orphan can sneak in.
//!
//! `verifyDataDir` walks a real data directory and refuses anything the helper's part of it holds
//! that no pattern names, so the registry cannot drift from what is written on disk.

const std = @import("std");
const io = @import("io");
const daemon = @import("helper_daemon");

const sys = io.sys;

pub const ArtifactKind = enum {
    /// Internal coordination state shared between `HelperDriver` and `ravine-helper`.
    internal_state,
    /// Host-guest transport channel (vsock / shared ring).
    guest_channel,
    /// Diagnostic output explicitly intended for operator/developer inspection.
    diagnostic_log,
    /// Consumed by an engine API read, stream server, or user-facing tool (e.g. `ssh`).
    api_consumed,
    /// Audited known gap: written on disk without a production consumer yet. Quarantined until
    /// wired to an API read or deleted.
    orphan_known_gap,
};

pub const Artifact = struct {
    pattern: []const u8,
    kind: ArtifactKind,
    writer: []const u8,
    consumer: []const u8,
    purpose: []const u8,
};

pub const ValidationError = error{
    EmptyPattern,
    DuplicatePattern,
    EmptyWriter,
    EmptyPurpose,
    MissingConsumer,
    UnexpectedConsumerOnOrphan,
    BadPlaceholder,
};

/// Every file, directory, and socket emitted by `ravine-helper` and `HelperDriver`, by its path
/// under the data directory. A pattern ending in `/` is a directory, one ending in `.sock` a
/// socket, any other a regular file. In a pattern, `<id>` is a computer's folder name
/// (`c-` and 16 lowercase hex digits, `helper_daemon.lease.folderName`), `<hex>` 16 lowercase hex
/// digits (a computer id) and `<n>` 12 decimal digits (a checkpoint, restore or fork id). A
/// directory a pattern goes through (`computers/`, `h/`) is a structural one and needs no entry.
pub const registry = [_]Artifact{
    .{
        .pattern = "h/<hex>.sock",
        .kind = .internal_state,
        .writer = "src/helper/runner/managed.zig (control.socketPath)",
        .consumer = "src/drivers/helper.zig",
        .purpose = "Authenticated Unix control socket for policy, secrets, checkpoints, and lifecycle",
    },
    .{
        .pattern = "run/record.sock",
        .kind = .api_consumed,
        .writer = "src/loop/record_server.zig (the engine listens; src/helper/runner/managed_record.zig sends)",
        .consumer = "src/loop/record_server.zig -> record.query / receipts.get",
        .purpose = "Outside facts and inside reports streamed from helper to engine recorder",
    },
    .{
        .pattern = "roots/shipped.pem",
        .kind = .internal_state,
        .writer = "src/helper/runner/managed.zig (mac_roots), at a start on a Mac that read another list",
        .consumer = "src/helper/boundary/relay.zig (the roots hosts' certificates are checked against)",
        .purpose = "The roots macOS ships and trusts for TLS servers, as a helper of this Mac read them last",
    },
    .{
        .pattern = "ssh/config",
        .kind = .api_consumed,
        .writer = "src/ssh/config.zig via src/drivers/helper.zig",
        .consumer = "macOS ssh client via Include / computers.ssh_info",
        .purpose = "Managed SSH Host aliases for reaching local computers",
    },
    .{
        .pattern = "ssh/remote.conf",
        .kind = .api_consumed,
        .writer = "src/ssh/include.zig (ensureMasterConfig) and src/ssh/fleet.zig",
        .consumer = "ssh client via ssh/ravine.conf Include for reaching computers on remote servers",
        .purpose = "Managed SSH Host aliases and CA CertificateFile entries for registered servers",
    },
    .{
        .pattern = "ssh/ravine.conf",
        .kind = .api_consumed,
        .writer = "src/ssh/include.zig (ensureMasterConfig) via src/drivers/helper.zig",
        .consumer = "User ~/.ssh/config single Include line (`server-set-up-from-add-server`)",
        .purpose = "Master Ravine SSH config including ssh/config and ssh/remote.conf",
    },
    .{
        .pattern = "computers/<id>/lease",
        .kind = .internal_state,
        .writer = "src/drivers/helper.zig (helper_daemon.lease)",
        .consumer = "src/helper/runner/managed.zig, src/drivers/helper.zig",
        .purpose = "Helper generation, policy epoch, allowed hosts, and computer identity",
    },
    .{
        .pattern = "computers/<id>/lock",
        .kind = .internal_state,
        .writer = "src/helper/runner/managed.zig (helper_daemon.lock)",
        .consumer = "src/drivers/helper.zig",
        .purpose = "Exclusive flock proving one live helper owns the computer",
    },
    .{
        .pattern = "computers/<id>/booted",
        .kind = .internal_state,
        .writer = "src/helper/daemon/daemon.zig (claim)",
        .consumer = "src/helper/daemon/daemon.zig",
        .purpose = "The generation a helper claimed before it booted, so launchd never boots one twice",
    },
    .{
        .pattern = "computers/<id>/disk.raw",
        .kind = .internal_state,
        .writer = "src/drivers/helper.zig (setup), src/helper/storage/chain.zig",
        .consumer = "libkrun VM root block device, src/helper/storage",
        .purpose = "The computer's live root filesystem disk",
    },
    .{
        .pattern = "computers/<id>/disk.raw.tmp",
        .kind = .internal_state,
        .writer = "src/drivers/helper.zig (setup clone)",
        .consumer = "src/drivers/helper.zig (renamed to disk.raw)",
        .purpose = "The base disk's clone while setup makes it",
    },
    .{
        .pattern = "computers/<id>/ckpt-<n>.data",
        .kind = .internal_state,
        .writer = "src/helper/storage/delta.zig",
        .consumer = "src/helper/storage/chain.zig",
        .purpose = "Copy-on-write bytes of a checkpoint's delta",
    },
    .{
        .pattern = "computers/<id>/ckpt-<n>.idx",
        .kind = .internal_state,
        .writer = "src/helper/storage/delta.zig",
        .consumer = "src/helper/storage/chain.zig",
        .purpose = "Block index of a checkpoint's delta",
    },
    .{
        .pattern = "computers/<id>/base-<n>.raw",
        .kind = .internal_state,
        .writer = "src/helper/storage/restore.zig",
        .consumer = "src/helper/storage/chain.zig",
        .purpose = "The live disk a restore replaced, kept as its save",
    },
    .{
        .pattern = "computers/<id>/restore.tmp",
        .kind = .internal_state,
        .writer = "src/helper/storage/restore.zig",
        .consumer = "src/helper/storage/restore.zig",
        .purpose = "A restore's disk while it is laid out",
    },
    .{
        .pattern = "computers/<id>/restore.marker",
        .kind = .internal_state,
        .writer = "src/helper/storage/restore.zig",
        .consumer = "src/helper/storage/restore.zig",
        .purpose = "A restore's commit: the save it names, until the swap ends",
    },
    .{
        .pattern = "computers/<id>/restore.effect",
        .kind = .internal_state,
        .writer = "src/drivers/helper.zig (markRestore)",
        .consumer = "src/drivers/helper.zig",
        .purpose = "The restore whose swap is out, until the lease holds its effect",
    },
    .{
        .pattern = "computers/<id>/fork-<n>.tmp",
        .kind = .internal_state,
        .writer = "src/helper/storage/fork.zig",
        .consumer = "src/helper/storage/fork.zig",
        .purpose = "A fork's disk while it is copied and scrubbed",
    },
    .{
        .pattern = "computers/<id>/fork-<n>.raw",
        .kind = .internal_state,
        .writer = "src/helper/storage/fork.zig",
        .consumer = "src/drivers/helper.zig, src/helper/runner/managed.zig (moved into the fork's folder)",
        .purpose = "A fork's disk once made",
    },
    .{
        .pattern = "computers/<id>/fork.token",
        .kind = .internal_state,
        .writer = "src/drivers/helper.zig, src/helper/runner/managed.zig, src/recipes/claim.zig (a recipe's stamp, taken by a setup)",
        .consumer = "src/helper/runner/managed.zig (ravine.fork on the kernel line)",
        .purpose = "The token of a fork, or of a computer made from a recipe, which its kernel line carries",
    },
    .{
        .pattern = "computers/<id>/machine.json",
        .kind = .internal_state,
        .writer = "src/recipes/claim.zig (a recipe's stamp, taken by a setup), src/drivers/helper.zig (a fork's, as its source's)",
        .consumer = "src/drivers/helper.zig (launch)",
        .purpose = "The CPUs and the memory of a computer made from a recipe, which every start of its helper is given",
    },
    .{
        .pattern = "computers/<id>/authority.seed",
        .kind = .internal_state,
        .writer = "src/helper/runner/managed_net.zig",
        .consumer = "src/helper/runner/managed_net.zig",
        .purpose = "Seed of the boundary's authority, so the computer trusts one authority on every start",
    },
    .{
        .pattern = "computers/<id>/journal.place",
        .kind = .internal_state,
        .writer = "src/helper/storage/journal_place.zig",
        .consumer = "src/helper/storage/journal_place.zig (Observer.placeAtStart)",
        .purpose = "Where the disk's journal was when a run last followed all its log holds, so that a start says of a log nobody followed that it is one",
    },
    .{
        .pattern = "computers/<id>/journal.tmp",
        .kind = .internal_state,
        .writer = "src/helper/storage/journal_place.zig",
        .consumer = "src/helper/storage/journal_place.zig",
        .purpose = "journal.place as it is written, renamed once it is on the drive",
    },
    .{
        .pattern = "computers/<id>/flush.failed",
        .kind = .internal_state,
        .writer = "src/helper/storage/unflushed.zig",
        .consumer = "src/helper/storage/unflushed.zig (Store.init)",
        .purpose = "What of the disk and its checkpoints a flush failed to put on the drive, written again by the next start",
    },
    .{
        .pattern = "computers/<id>/power.cut",
        .kind = .internal_state,
        .writer = "src/drivers/helper.zig (stopHelper)",
        .consumer = "src/helper/runner/managed.zig (startRecord)",
        .purpose = "That the computer's power was cut before it had shut down, until its next start puts it in the record",
    },
    .{
        .pattern = "computers/<id>/opinions.jsonl",
        .kind = .api_consumed,
        .writer = "src/helper/runner/managed_record.zig",
        .consumer = "src/loop/server.zig -> record.opinions / ravine record opinions / FlightRecorderView",
        .purpose = "Matcher fact and report opinions stored apart from the record (reports-matched-to-facts)",
    },
    .{
        .pattern = "computers/<id>/console.log",
        .kind = .diagnostic_log,
        .writer = "src/helper/runner/managed.zig",
        .consumer = "operator/developer boot diagnostics",
        .purpose = "VM serial console log",
    },
    .{
        .pattern = "computers/<id>/krun.log",
        .kind = .diagnostic_log,
        .writer = "src/helper/runner/managed.zig",
        .consumer = "operator/developer libkrun diagnostics",
        .purpose = "libkrun's own log",
    },
    .{
        .pattern = "computers/<id>/boundary.log",
        .kind = .diagnostic_log,
        .writer = "src/helper/runner/managed_net.zig (boundary.record)",
        .consumer = "operator diagnostics; test/acceptance/acceptance_runner.zig reads it and dumps its tail",
        .purpose = "The boundary's own lines, also sent to the recorder",
    },
    .{
        .pattern = "computers/<id>/boundary.log.1",
        .kind = .diagnostic_log,
        .writer = "src/helper/runner/managed_net.zig (boundary.record), once boundary.log is full",
        .consumer = "operator diagnostics; test/acceptance/acceptance_runner.zig reads it and dumps its tail",
        .purpose = "The lines before those of boundary.log",
    },
    .{
        .pattern = "computers/<id>/gvproxy.log",
        .kind = .diagnostic_log,
        .writer = "src/helper/runner/managed_net.zig (gvproxy's standard error, through daemon/bounded_log.zig)",
        .consumer = "operator diagnostics; test/acceptance/acceptance_runner.zig dumps its tail",
        .purpose = "gvproxy's log",
    },
    .{
        .pattern = "computers/<id>/helper.log",
        .kind = .diagnostic_log,
        .writer = "the helper, a child of the engine's, a launchd job (launchd.plist) or in a systemd scope with systemd-run, from src/drivers/helper.zig; src/helper/daemon/daemon.zig (logLine)",
        .consumer = "operator diagnostics",
        .purpose = "The helper's standard output and error, why a fork of the computer was not made, and which file of one held a private key that is cut",
    },
    .{
        .pattern = "computers/<id>/helper.plist",
        .kind = .internal_state,
        .writer = "src/drivers/helper.zig",
        .consumer = "launchd (launchctl bootstrap)",
        .purpose = "The helper's launchd job",
    },
    .{
        .pattern = "computers/<id>/ssh/",
        .kind = .internal_state,
        .writer = "src/drivers/helper.zig (provideSsh)",
        .consumer = "macOS ssh client via ssh/config",
        .purpose = "The computer's SSH identity and pinned host key",
    },
    .{
        .pattern = "computers/<id>/ssh/id_ed25519",
        .kind = .api_consumed,
        .writer = "src/drivers/helper.zig (provideSsh)",
        .consumer = "macOS ssh client (IdentityFile in ssh/config)",
        .purpose = "The key ssh signs in to the computer with",
    },
    .{
        .pattern = "computers/<id>/ssh/known_hosts",
        .kind = .api_consumed,
        .writer = "src/drivers/helper.zig (provideSsh)",
        .consumer = "macOS ssh client (UserKnownHostsFile in ssh/config)",
        .purpose = "The computer's pinned SSH host key",
    },
    .{
        .pattern = "h/<hex>-ssh",
        .kind = .guest_channel,
        .writer = "libkrun (vsock port 22, listening)",
        .consumer = "src/helper/runner/managed_ssh.zig -> ravine proxy",
        .purpose = "The guest's SSH over vsock",
    },
    .{
        .pattern = "h/<hex>-sign",
        .kind = .guest_channel,
        .writer = "src/helper/runner/managed.zig",
        .consumer = "guest BROWSER helper over vsock -> HelperDriver link_requested",
        .purpose = "Sign-in URL channel from guest browser helper to host approval queue",
    },
    .{
        .pattern = "h/<hex>-call",
        .kind = .guest_channel,
        .writer = "libkrun (vsock callback port, listening)",
        .consumer = "src/helper/runner/managed_signin.zig",
        .purpose = "A sign-in's callback forwarded into the guest",
    },
    .{
        .pattern = "h/<hex>-port",
        .kind = .guest_channel,
        .writer = "libkrun (vsock port agent port, listening)",
        .consumer = "src/helper/runner/managed_ports.zig -> HelperDriver listeners, forwards and preview",
        .purpose = "The guest's listening ports read, and the Mac's connections bridged to them",
    },
    .{
        .pattern = "h/<hex>-ca",
        .kind = .guest_channel,
        .writer = "src/helper/runner/managed_net.zig",
        .consumer = "guest over vsock (the boundary's authority as PEM)",
        .purpose = "The boundary's public certificate served to the guest, never written as a file",
    },
    .{
        .pattern = "h/<hex>-env",
        .kind = .guest_channel,
        .writer = "src/helper/runner/managed.zig (managed_net.EnvServer)",
        .consumer = "guest /usr/local/bin/ravine-env-sync over vsock port 2204",
        .purpose = "Read-only placeholder environment-variable channel (ENV_VAR=ravine-secret-<16hex>, never real values)",
    },
    .{
        .pattern = "h/<hex>-serv",
        .kind = .guest_channel,
        .writer = "src/helper/runner/managed_net.zig (boundary.service.listen)",
        .consumer = "guest ravine-mac-services over vsock port 2206 -> src/helper/boundary/service.zig -> the granted service on 127.0.0.1:<port>",
        .purpose = "The channel to the services of your Mac the computer is granted (host-service-channel): RVHS and a port, then HTTP/1.1 the boundary decides, records and forwards",
    },
    .{
        .pattern = "h/<hex>-list",
        .kind = .guest_channel,
        .writer = "src/helper/runner/managed_net.zig (boundary.service.listenList)",
        .consumer = "guest ravine-mac-services over vsock port 2207 (which ports to listen on inside)",
        .purpose = "The ports of the services of your Mac the computer is granted, one per line, read-only",
    },
    .{
        .pattern = "h/<hex>-hand",
        .kind = .internal_state,
        .writer = "src/helper/runner/managed_net.zig",
        .consumer = "gvproxy (-outbound-handoff)",
        .purpose = "Hand-off socket over which gvproxy passes outbound connections to the boundary",
    },
    .{
        .pattern = "computers/<id>/imports/",
        .kind = .internal_state,
        .writer = "src/drivers/import/journal.zig (ensureDir) via src/drivers/import/import.zig",
        .consumer = "src/drivers/import/import.zig (a retry of the import's effect)",
        .purpose = "The Mac's journal of the imports into this computer, so a retry goes on where the try before stopped",
    },
    .{
        .pattern = "computers/<id>/imports/<hex>.sending",
        .kind = .internal_state,
        .writer = "src/drivers/import/journal.zig (writeSending), before the first byte of each stream",
        .consumer = "src/drivers/import/import.zig (attempts, and the nonce of the last stream)",
        .purpose = "An import's digest, the nonce of the stream into the computer under way and how many streams were started",
    },
    .{
        .pattern = "computers/<id>/imports/<hex>.staged",
        .kind = .internal_state,
        .writer = "src/drivers/import/journal.zig (writeStaged), before the commit is asked",
        .consumer = "src/drivers/import/import.zig (a retry goes straight to the commit)",
        .purpose = "An import whose stage the computer said is whole: its digest, its nonce and the summary of what was sent",
    },
    .{
        .pattern = "computers/<id>/imports/<hex>.why",
        .kind = .internal_state,
        .writer = "src/drivers/import/journal.zig (writeNote), when the walk of the Mac stopped over one file, or went on without a folder above it",
        .consumer = "src/command/calls.zig (importAndWait), which prints it beside what the record holds",
        .purpose = "Which file of the Mac stopped an import, by its operation, or which folder it could not open, and why, in words",
    },
    .{
        .pattern = "computers/<id>/imports/<hex>.ignored",
        .kind = .internal_state,
        .writer = "src/drivers/import/journal.zig (writeNote), when the folder chosen is one Git ignores",
        .consumer = "src/command/calls.zig (importAndWait), and src/client/c.zig (ravine_engine_follow) for the app",
        .purpose = "That Git ignores the folder an import copied, by its operation",
    },
    .{
        .pattern = "computers/<id>/answers.log",
        .kind = .internal_state,
        .writer = "src/helper/boundary/hold.zig (via src/helper/runner/managed_net.zig)",
        .consumer = "src/helper/boundary/hold.zig on the helper's next start -> held/yes_spent events -> src/drivers/helper.zig",
        .purpose = "Your answers to held requests and every yes spent, flushed before a request goes on (YesSpentOnce); beside the disk, so no checkpoint holds it and no fork inherits it",
    },
};

/// Validates a registry slice: unique patterns, non-empty metadata, and every non-orphan entry
/// must name a consumer.
pub fn validate(items: []const Artifact) ValidationError!void {
    for (items, 0..) |item, i| {
        if (item.pattern.len == 0) return error.EmptyPattern;
        if (item.writer.len == 0) return error.EmptyWriter;
        if (item.purpose.len == 0) return error.EmptyPurpose;
        if (!wellFormed(item.pattern)) return error.BadPlaceholder;
        for (items[0..i]) |earlier| {
            if (std.mem.eql(u8, earlier.pattern, item.pattern)) return error.DuplicatePattern;
        }
        switch (item.kind) {
            .internal_state, .guest_channel, .diagnostic_log, .api_consumed => {
                if (item.consumer.len == 0) return error.MissingConsumer;
            },
            .orphan_known_gap => {
                if (item.consumer.len != 0) return error.UnexpectedConsumerOnOrphan;
            },
        }
    }
}

/// Whether every `<...>` of `pattern` is a placeholder `segmentMatches` knows, and no segment is
/// empty but a directory's last.
fn wellFormed(pattern: []const u8) bool {
    if (pattern[0] == '/') return false;
    var i: usize = 0;
    while (i < pattern.len) : (i += 1) {
        switch (pattern[i]) {
            '<' => {
                const close = std.mem.indexOfScalarPos(u8, pattern, i, '>') orelse return false;
                if (placeholderWidth(pattern[i + 1 .. close]) == null) return false;
                i = close;
            },
            '>' => return false,
            '/' => if (i + 1 < pattern.len and pattern[i + 1] == '/') return false,
            else => {},
        }
    }
    return true;
}

/// Counts entries marked `.orphan_known_gap` in `items`.
pub fn orphanCount(items: []const Artifact) usize {
    var count: usize = 0;
    for (items) |item| {
        switch (item.kind) {
            .orphan_known_gap => count += 1,
            .internal_state, .guest_channel, .diagnostic_log, .api_consumed => {},
        }
    }
    return count;
}

/// What the engine itself keeps at the top of the data directory (`src/loop/datadir.zig`, and the
/// imported extensions' store of `src/loop/server.zig`): not the helper's, so `verifyDataDir`
/// passes over it. An entry ending in `/` is a directory taken whole. On a Linux host it also
/// keeps the values of secrets there, encrypted, with their key (`io.keychain.File`), and asks
/// the directory's file system whether it shares blocks with two files it removes
/// (`storage.io.probeReflink`). The recipes are there too, which `ravine` keeps
/// (`src/recipes/store.zig`): their registry, the disk kept for each, the claims a setup takes
/// its disk from (`src/recipes/claim.zig`), what is known of the nixpkgs commits of their locks
/// (`src/recipes/checked.zig`), and the build computers' own data directory.
pub const engine_owned = [_][]const u8{
    "LAYOUT",
    "engine/",
    "record/",
    "run/engine.sock",
    "extensions/",
    "recipes/",
    "on-nixpkgs-unstable/",
    "rb/",
    "secrets.vault",
    "secrets.key",
    ".ravine-reflink-probe.src",
    ".ravine-reflink-probe.dst",
};

pub const VerifyError = error{
    /// A file, directory or socket no registry pattern names, or one whose kind is not the one
    /// its pattern says.
    UnregisteredArtifact,
    /// The computer's folder is not in the data directory.
    MissingComputerFolder,
    ReadFailed,
    NameTooLong,
    OutOfMemory,
};

/// The path, under the data directory, of the first artifact `scanDataDir` refused.
pub const Offender = struct {
    buf: sys.PathBuf = undefined,
    len: usize = 0,

    pub fn path(o: *const Offender) []const u8 {
        return o.buf[0..o.len];
    }
};

/// Walks `data_dir` and refuses every file, directory and socket that is neither the engine's
/// (`engine_owned`) nor named by a pattern of `items` with the kind the pattern says. The folder
/// of `computer` must be there. Symbolic links and other kinds of file are never registered.
pub fn verifyDataDir(gpa: std.mem.Allocator, data_dir: [:0]const u8, computer: u64) VerifyError!void {
    return scanDataDir(gpa, &registry, data_dir, computer, null);
}

/// `verifyDataDir` against `items`, naming the first artifact refused in `offender`.
pub fn scanDataDir(gpa: std.mem.Allocator, items: []const Artifact, data_dir: [:0]const u8, computer: u64, offender: ?*Offender) VerifyError!void {
    var folder: [18]u8 = undefined;
    var fb: sys.PathBuf = undefined;
    const own = sys.pathZ(&fb, "{s}/computers/{s}", .{ data_dir, daemon.lease.folderName(&folder, computer) }) catch return error.NameTooLong;
    const info = sys.stat(own) catch |err| return switch (err) {
        error.NotFound => error.MissingComputerFolder,
        else => error.ReadFailed,
    };
    switch (info.kind) {
        .directory => {},
        .file, .socket, .symlink, .other => return error.MissingComputerFolder,
    }
    var rel: sys.PathBuf = undefined;
    return walk(gpa, items, data_dir, &rel, 0, offender);
}

/// Checks every entry of the directory at `rel[0..rel_len]` under `data_dir`, and what each
/// directory it allows holds.
fn walk(gpa: std.mem.Allocator, items: []const Artifact, data_dir: [:0]const u8, rel: *sys.PathBuf, rel_len: usize, offender: ?*Offender) VerifyError!void {
    var db: sys.PathBuf = undefined;
    const dir = sys.pathZ(&db, "{s}/{s}", .{ data_dir, rel[0..rel_len] }) catch return error.NameTooLong;
    const names = sys.listDir(gpa, dir) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.ReadFailed,
    };
    defer sys.freeNames(gpa, names);
    for (names) |name| {
        const len = rel_len + name.len;
        if (len + 1 >= rel.len) return error.NameTooLong;
        @memcpy(rel[rel_len..][0..name.len], name);
        var pb: sys.PathBuf = undefined;
        const full = sys.pathZ(&pb, "{s}/{s}", .{ data_dir, rel[0..len] }) catch return error.NameTooLong;
        const shape: ?Shape = switch (try entryAt(full, name)) {
            .pass => continue,
            .check => |sh| sh,
            .refuse => null,
        };
        const path = rel[0..len];
        if (shape) |sh| {
            if (engineOwned(path, sh)) continue;
            switch (sh) {
                .directory => if (dirAllowed(items, path)) {
                    rel[len] = '/';
                    try walk(gpa, items, data_dir, rel, len + 1, offender);
                    continue;
                },
                .file, .socket => if (fileAllowed(items, path, sh)) continue,
            }
        }
        if (offender) |o| {
            @memcpy(o.buf[0..len], path);
            o.len = len;
        }
        return error.UnregisteredArtifact;
    }
}

/// What `walk` does with one entry of a directory: pass over it, check it against the registry as
/// what it is, or refuse it.
const Entry = union(enum) { pass, check: Shape, refuse };

/// What `walk` does with the entry `name` at `full`. The new file `sys.writeFileAtomic` writes
/// beside its target (`sys.isNewFileName`) is passed over while it is there and once it is renamed
/// onto its target between the listing and this look, so a scan of a helper at work never fails on
/// one; it names no artifact of its own. Any other entry that goes between the two is a failed
/// read, a new file's name on anything but a regular file is checked as any other entry, and
/// symbolic links and other kinds of file are refused.
fn entryAt(full: [:0]const u8, name: []const u8) VerifyError!Entry {
    const new_file = sys.isNewFileName(name);
    const info = sys.stat(full) catch |err| return switch (err) {
        error.NotFound => if (new_file) .pass else error.ReadFailed,
        else => error.ReadFailed,
    };
    return switch (info.kind) {
        .file => if (new_file) .pass else .{ .check = .file },
        .directory => .{ .check = .directory },
        .socket => .{ .check = .socket },
        .symlink, .other => .refuse,
    };
}

/// What a pattern names: a directory (ends in `/`), a socket (ends in `.sock`, or is in `h/`, which
/// holds nothing else) or a file.
pub const Shape = enum { file, directory, socket };

pub fn shapeOf(pattern: []const u8) Shape {
    if (std.mem.endsWith(u8, pattern, "/")) return .directory;
    if (std.mem.endsWith(u8, pattern, ".sock") or std.mem.startsWith(u8, pattern, "h/")) return .socket;
    return .file;
}

fn sameShape(a: Shape, b: Shape) bool {
    return switch (a) {
        .file => switch (b) {
            .file => true,
            .directory, .socket => false,
        },
        .directory => switch (b) {
            .directory => true,
            .file, .socket => false,
        },
        .socket => switch (b) {
            .socket => true,
            .file, .directory => false,
        },
    };
}

fn engineOwned(path: []const u8, shape: Shape) bool {
    for (engine_owned) |owned| {
        if (sameShape(shapeOf(owned), shape) and std.mem.eql(u8, std.mem.trimEnd(u8, owned, "/"), path)) return true;
    }
    return false;
}

/// Whether a directory at `path` is a pattern's own, or one a pattern goes through.
fn dirAllowed(items: []const Artifact, path: []const u8) bool {
    for (items) |item| {
        if (goesThrough(item.pattern, path)) return true;
    }
    for (engine_owned) |owned| {
        if (std.mem.startsWith(u8, owned, path) and owned.len > path.len and owned[path.len] == '/') return true;
    }
    return false;
}

/// Whether `pattern` names the directory `path` or something under it.
fn goesThrough(pattern: []const u8, path: []const u8) bool {
    var pat = std.mem.splitScalar(u8, pattern, '/');
    var got = std.mem.splitScalar(u8, path, '/');
    while (got.next()) |g| {
        const p = pat.next() orelse return false;
        if (!segmentMatches(p, g)) return false;
    }
    const rest: []const u8 = pat.next() orelse "";
    return rest.len != 0 or std.mem.endsWith(u8, pattern, "/");
}

fn fileAllowed(items: []const Artifact, path: []const u8, shape: Shape) bool {
    for (items) |item| {
        if (!sameShape(shapeOf(item.pattern), shape)) continue;
        if (pathMatches(item.pattern, path)) return true;
    }
    return false;
}

/// Whether `path` is named by `pattern`, segment by segment.
pub fn pathMatches(pattern: []const u8, path: []const u8) bool {
    var pat = std.mem.splitScalar(u8, std.mem.trimEnd(u8, pattern, "/"), '/');
    var got = std.mem.splitScalar(u8, path, '/');
    while (pat.next()) |p| {
        const g = got.next() orelse return false;
        if (!segmentMatches(p, g)) return false;
    }
    return got.next() == null;
}

/// Whether one segment of a path is named by one segment of a pattern and its placeholders.
fn segmentMatches(pattern: []const u8, name: []const u8) bool {
    var i: usize = 0;
    var j: usize = 0;
    while (i < pattern.len) {
        if (pattern[i] == '<') {
            const close = std.mem.indexOfScalarPos(u8, pattern, i, '>') orelse return false;
            const token = pattern[i + 1 .. close];
            const width = placeholderWidth(token) orelse return false;
            if (j + width > name.len) return false;
            const got = name[j..][0..width];
            if (std.mem.eql(u8, token, "id")) {
                if (!std.mem.startsWith(u8, got, "c-") or !allHex(got[2..])) return false;
            } else if (std.mem.eql(u8, token, "hex")) {
                if (!allHex(got)) return false;
            } else {
                for (got) |ch| if (!std.ascii.isDigit(ch)) return false;
            }
            i = close + 1;
            j += width;
        } else {
            if (j >= name.len or name[j] != pattern[i]) return false;
            i += 1;
            j += 1;
        }
    }
    return j == name.len;
}

fn placeholderWidth(token: []const u8) ?usize {
    if (std.mem.eql(u8, token, "id")) return 18;
    if (std.mem.eql(u8, token, "hex")) return 16;
    if (std.mem.eql(u8, token, "n")) return 12;
    return null;
}

fn allHex(text: []const u8) bool {
    for (text) |ch| switch (ch) {
        '0'...'9', 'a'...'f' => {},
        else => return false,
    };
    return true;
}

/// Looks up a registered artifact by exact pattern.
pub fn find(items: []const Artifact, pattern: []const u8) ?Artifact {
    for (items) |item| {
        if (std.mem.eql(u8, item.pattern, pattern)) return item;
    }
    return null;
}

test "helper artifact registry is valid and bounds quarantined orphan count" {
    try validate(&registry);
    // Quarantined ceiling tightened from 2 -> 1 (B20 authority.pem) -> 0 (B15 opinions.jsonl wired).
    // Never raise this number: every emitted helper artifact must declare a real consumer.
    try std.testing.expectEqual(@as(usize, 0), orphanCount(&registry));
    try std.testing.expect(find(&registry, "run/record.sock") != null);
    try std.testing.expect(find(&registry, "h/<hex>.sock") != null);
    try std.testing.expect(find(&registry, "computers/<id>/opinions.jsonl") != null);
    try std.testing.expect(find(&registry, "computers/<id>/authority.pem") == null);
}

test "planted fault: artifact validation catches missing consumer, duplicates, and orphan drift" {
    const missing_consumer = [_]Artifact{.{
        .pattern = "computers/<id>/mystery.jsonl",
        .kind = .api_consumed,
        .writer = "src/helper/runner/managed.zig",
        .consumer = "",
        .purpose = "Planted orphan claiming to be API consumed",
    }};
    try std.testing.expectError(error.MissingConsumer, validate(&missing_consumer));

    const duplicate = [_]Artifact{
        .{ .pattern = "record.sock", .kind = .api_consumed, .writer = "a", .consumer = "b", .purpose = "c" },
        .{ .pattern = "record.sock", .kind = .api_consumed, .writer = "d", .consumer = "e", .purpose = "f" },
    };
    try std.testing.expectError(error.DuplicatePattern, validate(&duplicate));

    const stale_orphan = [_]Artifact{.{
        .pattern = "computers/<id>/opinions.jsonl",
        .kind = .orphan_known_gap,
        .writer = "src/helper/runner/managed_record.zig",
        .consumer = "src/loop/server.zig",
        .purpose = "Wired to a consumer without removing quarantine",
    }};
    try std.testing.expectError(error.UnexpectedConsumerOnOrphan, validate(&stale_orphan));
}

test "registry patterns name the paths the helper writes, and nothing beside them" {
    try std.testing.expect(pathMatches("computers/<id>/ckpt-<n>.idx", "computers/c-00000000c0ffee01/ckpt-000000000001.idx"));
    try std.testing.expect(!pathMatches("computers/<id>/ckpt-<n>.idx", "computers/c-00000000c0ffee01/ckpt-1.idx"));
    try std.testing.expect(!pathMatches("computers/<id>/ckpt-<n>.idx", "computers/c-fork/ckpt-000000000001.idx"));
    try std.testing.expect(!pathMatches("computers/<id>/ckpt-<n>.idx", "computers/c-00000000C0FFEE01/ckpt-000000000001.idx"));
    try std.testing.expect(pathMatches("h/<hex>.sock", "h/00000000c0ffee01.sock"));
    try std.testing.expect(!pathMatches("h/<hex>.sock", "h/00000000c0ffee01.sock.old"));
    try std.testing.expect(pathMatches("h/<hex>-ca", "h/00000000c0ffee01-ca"));
    try std.testing.expect(!pathMatches("h/<hex>-ca", "h/00000000c0ffee01-cab"));
    for (std.enums.values(daemon.control.Socket)) |which| {
        var buf: [32]u8 = undefined;
        const item = find(&registry, try std.fmt.bufPrint(&buf, "h/<hex>-{s}", .{which.name()})) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(Shape.socket, shapeOf(item.pattern));
    }
    try std.testing.expect(!pathMatches("computers/<id>/lease", "computers/c-00000000c0ffee01/lease/x"));
    try std.testing.expect(dirAllowed(&registry, "computers"));
    try std.testing.expect(dirAllowed(&registry, "computers/c-00000000c0ffee01"));
    try std.testing.expect(dirAllowed(&registry, "computers/c-00000000c0ffee01/ssh"));
    try std.testing.expect(dirAllowed(&registry, "run"));
    try std.testing.expect(!dirAllowed(&registry, "computers/c-00000000c0ffee01/deltas"));
    try std.testing.expect(!dirAllowed(&registry, "computers/c-00000000c0ffee01/lease"));
    try std.testing.expectError(error.BadPlaceholder, validate(&.{.{ .pattern = "computers/<cid>/x", .kind = .internal_state, .writer = "w", .consumer = "c", .purpose = "p" }}));
}

test "planted fault: verifyDataDir refuses an unlisted file, a wrong kind, a stray folder and a missing computer" {
    const T = struct {
        /// Makes a file `rel` under `root`, with what it needs above it.
        fn plant(root: [:0]const u8, rel: []const u8) !void {
            var it = std.mem.splitScalar(u8, rel, '/');
            var len: usize = 0;
            var buf: sys.PathBuf = undefined;
            while (it.next()) |seg| {
                const at = if (len == 0) seg.len else len + 1 + seg.len;
                len = at;
                if (it.peek() == null) break;
                const d = try sys.pathZ(&buf, "{s}/{s}", .{ root, rel[0..len] });
                sys.mkdirPrivate(d) catch {};
            }
            var fb: sys.PathBuf = undefined;
            const path = try sys.pathZ(&fb, "{s}/{s}", .{ root, rel });
            const fd = try sys.open(path, .write_create);
            defer sys.close(fd);
            try sys.writeAll(fd, "x");
        }

        fn removeTree(path: [:0]const u8) void {
            const info = sys.stat(path) catch return;
            if (info.kind == .directory) {
                const names = sys.listDir(std.testing.allocator, path) catch return;
                defer sys.freeNames(std.testing.allocator, names);
                for (names) |name| {
                    var buf: sys.PathBuf = undefined;
                    removeTree(sys.pathZ(&buf, "{s}/{s}", .{ path, name }) catch continue);
                }
                sys.rmdir(path) catch {};
            } else sys.unlink(path) catch {};
        }
    };
    const plant = T.plant;
    const removeTree = T.removeTree;
    const gpa = std.testing.allocator;
    const dir = try daemon.lock.TestDir.make();
    defer removeTree(dir.path());
    const id: u64 = 0x00000000c0ffee01;
    const c = "computers/c-00000000c0ffee01/";
    // A computer missing its folder.
    try std.testing.expectError(error.MissingComputerFolder, verifyDataDir(gpa, dir.path(), id));
    for ([_][]const u8{ c ++ "lease", c ++ "lock", c ++ "disk.raw", c ++ "ckpt-000000000001.idx", c ++ "ckpt-000000000001.data", c ++ "ssh/known_hosts", c ++ "opinions.jsonl", c ++ "imports/000000000000005e.sending", c ++ "imports/000000000000005e.staged", c ++ "imports/000000000000002a.why", c ++ "imports/000000000000002a.ignored", "ssh/config", "ssh/remote.conf", "ssh/ravine.conf", "LAYOUT", "engine/state.a", "record/h1/c1/x", "secrets.vault", "secrets.key", ".ravine-reflink-probe.src", "recipes/claims/web.lock", "on-nixpkgs-unstable/a1-b2", "recipes/claims/.taken-00000000c0ffee01/disk.raw", "recipes/cache/arm64-a1/disk.raw", "rb/computers/c-0000000000000001/disk.raw" }) |rel| try plant(dir.path(), rel);
    // The control socket, a socket indeed.
    var hb: sys.PathBuf = undefined;
    try sys.mkdirPrivate(try sys.pathZ(&hb, "{s}/h", .{dir.path()}));
    var sb: sys.PathBuf = undefined;
    var listener = try daemon.control.Listener.open(try sys.pathZ(&sb, "{s}/h/00000000c0ffee01.sock", .{dir.path()}));
    defer listener.close();
    try verifyDataDir(gpa, dir.path(), id);

    // Each fault planted, then what to remove to take it away again.
    const Fault = struct { plant: []const u8, remove: []const u8 };
    const faults = [_]Fault{
        // A file no pattern names, in the computer's folder, at the top and in a registered directory.
        .{ .plant = c ++ "mystery.jsonl", .remove = c ++ "mystery.jsonl" },
        .{ .plant = "stray.txt", .remove = "stray.txt" },
        .{ .plant = c ++ "ssh/id_rsa", .remove = c ++ "ssh/id_rsa" },
        // A checkpoint whose id is not twelve digits.
        .{ .plant = c ++ "ckpt-1.idx", .remove = c ++ "ckpt-1.idx" },
        // A socket's name, as a regular file.
        .{ .plant = "h/00000000c0ffee01-env", .remove = "h/00000000c0ffee01-env" },
        .{ .plant = "h/00000000c0ffee01-serv", .remove = "h/00000000c0ffee01-serv" },
        // A file under a directory no pattern names.
        .{ .plant = c ++ "deltas/0", .remove = c ++ "deltas" },
        // A folder that is no computer's.
        .{ .plant = "computers/c-fork/disk.raw", .remove = "computers/c-fork" },
        // The authority's key, which must never be written.
        .{ .plant = c ++ "authority.pem", .remove = c ++ "authority.pem" },
        // An import's journal named by no effect, and a file the journal never writes.
        .{ .plant = c ++ "imports/5e.staged", .remove = c ++ "imports/5e.staged" },
        .{ .plant = c ++ "imports/000000000000005e.done", .remove = c ++ "imports/000000000000005e.done" },
    };
    for (faults) |f| {
        try plant(dir.path(), f.plant);
        var o: Offender = .{};
        try std.testing.expectError(error.UnregisteredArtifact, scanDataDir(gpa, &registry, dir.path(), id, &o));
        try std.testing.expect(std.mem.startsWith(u8, f.plant, o.path()));
        var pb: sys.PathBuf = undefined;
        removeTree(try sys.pathZ(&pb, "{s}/{s}", .{ dir.path(), f.remove }));
        try verifyDataDir(gpa, dir.path(), id);
    }

    // The new file of a `sys.writeFileAtomic` under way, beside its target, is passed over, here
    // and at the top, and so is one renamed onto its target between the listing and the look at it.
    try plant(dir.path(), c ++ ".new-0123456789abcdef");
    try plant(dir.path(), ".new-1f");
    try verifyDataDir(gpa, dir.path(), id);
    var gone: sys.PathBuf = undefined;
    try std.testing.expectEqual(Entry.pass, try entryAt(try sys.pathZ(&gone, "{s}/{s}.new-2a", .{ dir.path(), c }), ".new-2a"));
    // A permanent file that goes between the listing and the look at it is a failed read.
    try std.testing.expectError(error.ReadFailed, entryAt(try sys.pathZ(&gone, "{s}/{s}lease2", .{ dir.path(), c }), "lease2"));

    // Only the names `sys.writeFileAtomic` gives, and only on regular files: anything else is
    // refused as before.
    const near = [_]Fault{
        .{ .plant = c ++ ".new-xyz", .remove = c ++ ".new-xyz" },
        .{ .plant = c ++ ".new-", .remove = c ++ ".new-" },
        .{ .plant = c ++ ".new-ABCD", .remove = c ++ ".new-ABCD" },
        .{ .plant = c ++ ".new-0123456789abcdef0", .remove = c ++ ".new-0123456789abcdef0" },
        .{ .plant = c ++ "lease.new-1f", .remove = c ++ "lease.new-1f" },
        .{ .plant = c ++ ".new-3b/x", .remove = c ++ ".new-3b" },
    };
    for (near) |f| {
        try plant(dir.path(), f.plant);
        var o: Offender = .{};
        try std.testing.expectError(error.UnregisteredArtifact, scanDataDir(gpa, &registry, dir.path(), id, &o));
        try std.testing.expect(std.mem.startsWith(u8, f.plant, o.path()));
        var pb: sys.PathBuf = undefined;
        removeTree(try sys.pathZ(&pb, "{s}/{s}", .{ dir.path(), f.remove }));
        try verifyDataDir(gpa, dir.path(), id);
    }
}
