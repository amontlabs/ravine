//! Canonical registry of every file, directory, and Unix socket written by `ravine-helper` or
//! `HelperDriver` inside a data directory or computer folder (`feature-contracts-and-scenarios`).
//!
//! Every emitted artifact is declared here with its kind, writer, consumer, and purpose so an
//! output written by a helper can never silently become a dead orphan that no API read, engine
//! surface, or diagnostic consumer reads. Audited pre-existing orphans are explicitly quarantined
//! under `.orphan_known_gap` with a hard count ceiling so no new orphan can sneak in.

const std = @import("std");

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
};

/// Every file, directory, and socket emitted by `ravine-helper` and `HelperDriver`.
pub const registry = [_]Artifact{
    .{
        .pattern = "computers/<id>/lease.json",
        .kind = .internal_state,
        .writer = "src/drivers/helper.zig (helper_daemon.lease)",
        .consumer = "src/helper/runner/managed.zig, src/drivers/helper.zig",
        .purpose = "Helper generation, policy epoch, allowed hosts, and computer identity",
    },
    .{
        .pattern = "computers/<id>/helper.lock",
        .kind = .internal_state,
        .writer = "src/helper/runner/managed.zig (helper_daemon.lock)",
        .consumer = "src/drivers/helper.zig",
        .purpose = "Exclusive flock proving one live helper owns the computer",
    },
    .{
        .pattern = "computers/<id>/control.sock",
        .kind = .internal_state,
        .writer = "src/helper/runner/serve.zig",
        .consumer = "src/drivers/helper.zig",
        .purpose = "Authenticated Unix control socket for policy, secrets, checkpoints, and lifecycle",
    },
    .{
        .pattern = "record.sock",
        .kind = .api_consumed,
        .writer = "src/helper/runner/managed_record.zig",
        .consumer = "src/loop/record_server.zig -> record.query / receipts.get",
        .purpose = "Outside facts and inside reports streamed from helper to engine recorder",
    },
    .{
        .pattern = "computers/<id>/gvproxy.sock",
        .kind = .internal_state,
        .writer = "src/helper/daemon/gvproxy.zig",
        .consumer = "libkrun VM virtio-net",
        .purpose = "Virtual NIC socket between gvproxy and the Linux guest",
    },
    .{
        .pattern = "computers/<id>/boundary.sock",
        .kind = .internal_state,
        .writer = "src/helper/runner/managed_net.zig",
        .consumer = "gvproxy forwarder",
        .purpose = "Boundary relay Unix socket enforcing network mode, TLS inspection, and secret swap",
    },
    .{
        .pattern = "computers/<id>/signin.sock",
        .kind = .guest_channel,
        .writer = "src/helper/runner/managed.zig",
        .consumer = "guest BROWSER helper over vsock -> HelperDriver link_requested",
        .purpose = "Sign-in URL channel from guest browser helper to host approval queue",
    },
    .{
        .pattern = "computers/<id>/env.sock",
        .kind = .guest_channel,
        .writer = "src/helper/runner/managed.zig (managed_net.EnvServer)",
        .consumer = "guest /usr/local/bin/ravine-env-sync over vsock port 2204",
        .purpose = "Read-only placeholder environment-variable channel (ENV_VAR=ravine-secret-<16hex>, never real values)",
    },
    .{
        .pattern = "computers/<id>/kernel.ring",
        .kind = .guest_channel,
        .writer = "guest Linux probe over virtio/shared ring",
        .consumer = "src/helper/runner/managed_record.zig (matcher)",
        .purpose = "Unverified inside process reports fed into identifier-keyed matcher",
    },
    .{
        .pattern = "computers/<id>/console.log",
        .kind = .diagnostic_log,
        .writer = "src/helper/runner/managed.zig",
        .consumer = "operator/developer boot diagnostics",
        .purpose = "VM serial console log",
    },
    .{
        .pattern = "computers/<id>/deltas/",
        .kind = .internal_state,
        .writer = "src/helper/storage/store.zig",
        .consumer = "src/helper/runner/managed.zig, src/drivers/helper.zig",
        .purpose = "Copy-on-write checkpoint deltas and disk chain metadata",
    },
    .{
        .pattern = "computers/<id>/active.raw",
        .kind = .internal_state,
        .writer = "src/helper/storage/store.zig",
        .consumer = "libkrun VM root block device",
        .purpose = "Active CoW root filesystem disk image for the computer",
    },
    .{
        .pattern = "ssh_config",
        .kind = .api_consumed,
        .writer = "src/ssh/entries.zig via src/drivers/helper.zig",
        .consumer = "macOS ssh client via Include / computers.ssh_info",
        .purpose = "Managed SSH Host aliases for reaching running computers",
    },
    // Audited known gap (research/2026-12-08-mvp-contract-audit/README.md B15).
    // Remove from `.orphan_known_gap` when wired to an API consumer or deleted.
    .{
        .pattern = "computers/<id>/opinions.jsonl",
        .kind = .orphan_known_gap,
        .writer = "src/helper/runner/managed_record.zig",
        .consumer = "",
        .purpose = "Quarantined audit gap B15: written by helper, no engine/CLI/app reader yet",
    },
};

/// Validates a registry slice: unique patterns, non-empty metadata, and every non-orphan entry
/// must name a consumer.
pub fn validate(items: []const Artifact) ValidationError!void {
    for (items, 0..) |item, i| {
        if (item.pattern.len == 0) return error.EmptyPattern;
        if (item.writer.len == 0) return error.EmptyWriter;
        if (item.purpose.len == 0) return error.EmptyPurpose;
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

/// Looks up a registered artifact by exact pattern.
pub fn find(items: []const Artifact, pattern: []const u8) ?Artifact {
    for (items) |item| {
        if (std.mem.eql(u8, item.pattern, pattern)) return item;
    }
    return null;
}

test "helper artifact registry is valid and bounds quarantined orphan count" {
    try validate(&registry);
    // Quarantined ceiling tightened from 2 -> 1 after removing dead orphan authority.pem (B20).
    // Never raise this number; lower it to 0 when B15 (opinions.jsonl) is resolved.
    try std.testing.expectEqual(@as(usize, 1), orphanCount(&registry));
    try std.testing.expect(find(&registry, "record.sock") != null);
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
