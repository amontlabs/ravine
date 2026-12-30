//! The engine's protocol, version 10: the one definition of every message, call, reply, event and
//! named failure between the engine and its clients (`mvp-api`). The C interface and the `ravine`
//! command are derived from it.
//!
//! Everything here is encoded by one codec (`encode`, `decodeInto`): little-endian integers,
//! enums by their tag, optionals by a presence byte, bounded text and lists by a length and then
//! only the used items. A reader refuses unknown tags, lengths over their bound and trailing bytes.
//! What is added to an answer without a new version is therefore asked for by a call an older engine
//! answers with nothing, as `diff_gaps` is.

const std = @import("std");
const ids = @import("../core/ids.zig");

pub const SessionId = ids.SessionId;
pub const ComputerId = ids.ComputerId;
pub const SecretId = ids.SecretId;
pub const LinkId = ids.LinkId;
pub const PortId = ids.PortId;
pub const OperationId = ids.OperationId;
pub const EffectId = ids.EffectId;
pub const CheckpointId = ids.CheckpointId;
pub const ReceiptId = ids.ReceiptId;
pub const EventSeq = ids.EventSeq;
pub const HistoryId = ids.HistoryId;

/// The limits this build's tables are made with (`core/limits.zig`), chosen when building. The
/// whole state travels as its tables, so an engine and a client hold as many rows only when they
/// are built with the same one.
pub const limits_profile = @import("build_options").limits_profile;

/// The protocol version this definition describes. Version 10: a computer its helper paused for its
/// disk says so (`ComputerRow.pause_cause`), it may go from running to paused with no pause of
/// yours, and clients can browse and search records newest-first on disk (`record.browse`,
/// `ReadReply.record_browse`). Version 9: a computer's listening ports are
/// reported (`listeners_changed`), a port is opened as a forward or as the computer's preview
/// (`ports.open`), and ports are pre-granted and revoked by range (`ports.grant`,
/// `ports.revoke`); a port's row says who granted it. Version 8: you may grant a computer a channel
/// to one TCP port of your Mac's loopback (`ComputerRow.services`, `network.grant_service` and
/// `network.revoke_service`), and a rule may name such a service and a field of a request's JSON
/// body (`Rule.service`, `Rule.field`); an ask line may hold a call to one. Version 7: a file or a
/// folder of your Mac is copied into a computer once, at setup (`Setup.copy_in`) or later
/// (`computers.import`), as an operation of its own that holds the computer, and each copy is told
/// by one `files_imported` event. Version 6: a rule may match the tools a model
/// call turns on that the provider runs (`Rule.tool`), and names the extension that brought it
/// (`Rule.extension`); a rule's reason holds 200 bytes, an extension's question whole. Version 5:
/// a computer has rules that allow,
/// hold or deny (`allow-hold-or-deny`), may ask on unlisted hosts, and holds an open ask of the
/// requests held for your answer, which you answer by line (`held-requests-and-asks`). Version 4:
/// a computer's row and its host lists
/// carry the hosts whose traffic is read, and reading a host is a call, an event and an operation
/// of its own. Version 3 had none of them; it carried, as version 4 does, the nonce a `welcome`
/// gives every later message, and the states, events and outcomes of a helper's generation and
/// policy numbers, which version 2 had not.
pub const version: u16 = 10;
/// The versions a reader of this build accepts, oldest first. Any other is refused with
/// `version_unsupported`.
pub const versions_read = [_]u16{ 8, 9, 10 };

/// The highest protocol version present in both `offered` and `versions_read`, or null when the
/// two sets do not overlap.
pub fn negotiateVersion(offered: []const u16) ?u16 {
    var chosen: ?u16 = null;
    for (offered) |v| {
        if (std.mem.indexOfScalar(u16, &versions_read, v) == null) continue;
        if (chosen) |best| {
            if (v > best) chosen = v;
        } else {
            chosen = v;
        }
    }
    return chosen;
}

// ---------------------------------------------------------------------------------------------
// Framing
// ---------------------------------------------------------------------------------------------

pub const magic = "RAVN".*;
pub const header_size = 64;
pub const body_size_max = 131072;
/// The most bytes a client holds of one answer that comes in several messages: of a text in chunks as
/// it came, and of a list read page by page as the JSON it is handed out as.
pub const answer_size_max: usize = 64 << 20;

pub const Kind = enum(u16) {
    hello = 1,
    welcome = 2,
    register = 3,
    registered = 4,
    request = 5,
    reply = 6,
    read = 7,
    state = 8,
    follow = 9,
    events = 10,
    resync = 11,
    error_msg = 12,
    stop_engine = 13,
};

pub const Header = struct {
    version: u16,
    kind: Kind,
    body_size: u32,
    body_crc: u32,
    /// 0 before `registered`.
    session: u64,
    /// The request's number in its session; 0 for a message that is not a request.
    number: u64,
    /// The nonce the engine's `welcome` gave this connection, echoed by every message after it
    /// (`who-can-call-the-engine-v2`); zero in a `hello` and in what the engine sends.
    nonce: [nonce_size]u8 = @splat(0),
};

/// The size of the nonce a `welcome` gives and every later message of the connection echoes.
pub const nonce_size = 32;

pub const HeaderError = error{
    BadMagic,
    VersionUnsupported,
    UnknownKind,
    BodyTooLarge,
};

pub const FrameError = error{ BodyTooLarge, BodySizeMismatch, CrcMismatch };

/// What the transport does with a message that fails framing.
pub const FrameVerdict = union(enum) {
    /// Close the connection; nothing in the message reaches the core.
    close,
    /// Answer with this error, then close.
    refuse: ErrorCode,
};

pub fn headerVerdict(err: HeaderError) FrameVerdict {
    return switch (err) {
        error.BadMagic, error.UnknownKind, error.BodyTooLarge => .close,
        error.VersionUnsupported => .{ .refuse = .version_unsupported },
    };
}

pub fn frameVerdict(err: FrameError) FrameVerdict {
    return switch (err) {
        error.BodyTooLarge, error.BodySizeMismatch, error.CrcMismatch => .close,
    };
}

/// Slicing-by-8 CRC32C tables (Castagnoli, reflected polynomial `0x82F6_3B78`). Kept local here
/// because `protocol` has no dependency on `helper/storage`, which keeps its own table for the
/// same reason.
const crc32c_tables: [8][256]u32 = blk: {
    @setEvalBranchQuota(50_000);
    const poly: u32 = 0x82F6_3B78;
    var t: [8][256]u32 = undefined;
    for (&t[0], 0..) |*e, i| {
        var c: u32 = i;
        for (0..8) |_| c = (c >> 1) ^ ((c & 1) * poly);
        e.* = c;
    }
    for (1..8) |k| {
        for (0..256) |i| {
            const prev = t[k - 1][i];
            t[k][i] = (prev >> 8) ^ t[0][prev & 0xFF];
        }
    }
    break :blk t;
};

pub fn crc32c(bytes: []const u8) u32 {
    var c: u32 = 0xFFFF_FFFF;
    var i: usize = 0;
    while (i + 8 <= bytes.len) : (i += 8) {
        const lo = std.mem.readInt(u32, bytes[i..][0..4], .little) ^ c;
        const hi = std.mem.readInt(u32, bytes[i + 4 ..][0..4], .little);
        c = crc32c_tables[7][lo & 0xFF] ^
            crc32c_tables[6][(lo >> 8) & 0xFF] ^
            crc32c_tables[5][(lo >> 16) & 0xFF] ^
            crc32c_tables[4][lo >> 24] ^
            crc32c_tables[3][hi & 0xFF] ^
            crc32c_tables[2][(hi >> 8) & 0xFF] ^
            crc32c_tables[1][(hi >> 16) & 0xFF] ^
            crc32c_tables[0][hi >> 24];
    }
    while (i < bytes.len) : (i += 1) {
        c = crc32c_tables[0][(c ^ bytes[i]) & 0xFF] ^ (c >> 8);
    }
    return ~c;
}

pub fn encodeHeader(header: Header, out: *[header_size]u8) void {
    out[0..4].* = magic;
    std.mem.writeInt(u16, out[4..6], header.version, .little);
    std.mem.writeInt(u16, out[6..8], @backingInt(header.kind), .little);
    std.mem.writeInt(u32, out[8..12], header.body_size, .little);
    std.mem.writeInt(u32, out[12..16], header.body_crc, .little);
    std.mem.writeInt(u64, out[16..24], header.session, .little);
    std.mem.writeInt(u64, out[24..32], header.number, .little);
    out[32..64].* = header.nonce;
}

pub fn decodeHeader(bytes: *const [header_size]u8) HeaderError!Header {
    if (!std.mem.eql(u8, bytes[0..4], &magic)) return error.BadMagic;
    const v = std.mem.readInt(u16, bytes[4..6], .little);
    const kind = std.enums.fromInt(Kind, std.mem.readInt(u16, bytes[6..8], .little)) orelse {
        if (std.mem.indexOfScalar(u16, &versions_read, v) == null) return error.VersionUnsupported;
        return error.UnknownKind;
    };
    const version_ok = switch (kind) {
        // `hello` carries `Hello.versions` so a client with a different newest version still
        // reaches handshake version negotiation (or receives a clean `version_unsupported` reply).
        .hello => v >= 1,
        .welcome, .register, .registered, .request, .reply, .read, .state, .follow, .events, .resync, .error_msg, .stop_engine => std.mem.indexOfScalar(u16, &versions_read, v) != null,
    };
    if (!version_ok) return error.VersionUnsupported;
    const body_size = std.mem.readInt(u32, bytes[8..12], .little);
    if (body_size > body_size_max) return error.BodyTooLarge;
    return .{
        .version = v,
        .kind = kind,
        .body_size = body_size,
        .body_crc = std.mem.readInt(u32, bytes[12..16], .little),
        .session = std.mem.readInt(u64, bytes[16..24], .little),
        .number = std.mem.readInt(u64, bytes[24..32], .little),
        .nonce = bytes[32..64].*,
    };
}

/// Checks a body against the header that announced it.
pub fn checkFrame(header: Header, body: []const u8) FrameError!void {
    return checkFrameSum(header, body.len, crc32c(body));
}

/// `checkFrame` of a body of `len` bytes whose `crc32c` the transport took as `sum`.
pub fn checkFrameSum(header: Header, len: usize, sum: u32) FrameError!void {
    if (len > body_size_max) return error.BodyTooLarge;
    if (len != header.body_size) return error.BodySizeMismatch;
    if (sum != header.body_crc) return error.CrcMismatch;
}

/// Where a call comes from. The transport sets it from the way the call arrived, never from what
/// the call says (`who-can-call-the-engine`).
pub const CallerOrigin = enum(u8) {
    host = 1,
    /// Reserved for calls from inside a computer, after MVP. Refused with `not_allowed` in MVP.
    computer = 2,
};

// ---------------------------------------------------------------------------------------------
// Named failures
// ---------------------------------------------------------------------------------------------

/// A number never names two failures: 13 and 18 name nothing.
pub const ErrorCode = enum(u16) {
    engine_unreachable = 1,
    version_unsupported = 2,
    unauthenticated = 3,
    invalid_input = 4,
    session_evicted = 5,
    number_too_low = 6,
    content_differs = 7,
    source_full = 8,
    table_full = 9,
    record_behind = 10,
    outcome_unknown = 11,
    not_allowed = 12,
    disk_too_small = 14,
    unknown_computer = 15,
    invalid_state = 16,
    operation_under_way = 17,
    computer_running = 19,
    invalid_host = 20,
    duplicate_secret_name = 21,
    empty_hosts = 22,
    unknown_secret = 23,
    unknown_checkpoint = 24,
    unknown_link = 25,
    port_busy = 26,
    expired = 27,
    unknown_port = 28,
    not_supported_in_mvp = 29,
    unknown_receipt = 30,
    write_failed = 31,
    state_damaged = 32,
    log_damaged = 33,
    driver_failed = 34,
    /// The manifest is not the one whose grants were shown: nothing changed, and what is shown
    /// now is to be confirmed again.
    changed_since_shown = 35,
    /// No extension, shipped or imported, has this id.
    unknown_extension = 36,
    /// An extension Ravine ships is part of Ravine: it is never removed, and its id is never
    /// another's.
    shipped_with_ravine = 37,
    /// The extension is enabled on a computer, or a change of it is under way there: it is
    /// disabled first.
    extension_enabled = 38,
    /// The manifest was refused: the reply names why and where.
    manifest_refused = 39,
    /// An extension of this id is already imported.
    already_imported = 40,
    /// The extension is already installed on the computer: it is enabled, not installed again.
    extension_installed = 41,
    /// The extension is not installed on the computer, or not in the state the call needs.
    extension_not_installed = 42,
    /// A rule the extension brings has the id of a rule the computer already has.
    rule_id_taken = 45,
    /// No panel of that id is in the extension named, or no extension has that id.
    unknown_panel = 43,
    /// The panel is there, and its spec is refused (`panels.spec.Error`), or its file is not held.
    panel_refused = 44,
    /// The file or folder named on your Mac cannot be opened or read, or is neither a file nor a
    /// folder.
    source_unreadable = 46,
    /// Something is already at the destination in the computer: nothing is ever replaced.
    destination_exists = 47,
    /// What would be copied passes a bound of an import: its files, its bytes, the length of a
    /// path or the depth of a folder.
    import_too_large = 48,
    /// A file changed while it was copied: the import ends with nothing placed.
    source_changed = 49,
    /// The computer's disk has too little room for what is copied: nothing is placed.
    guest_disk_full = 50,
    /// What was named is left out by the import's filters itself, an env file or Git-ignored:
    /// there is nothing to copy.
    nothing_to_import = 51,
    /// A service's port is 0, or below 1024, where only a privileged program listens.
    invalid_port = 52,
    /// The computer is granted that port already: it is revoked first.
    service_granted = 53,
    /// The computer is granted no service on that port.
    unknown_service = 54,
    /// A held call to a service is answered once: Allow once or Deny, never a rule.
    once_only = 55,
    /// The range overlaps a range of ports already pre-granted on the computer.
    port_grant_overlaps = 56,
    /// No pre-grant of the computer is exactly this range.
    unknown_port_grant = 57,
};

// ---------------------------------------------------------------------------------------------
// Bounded values
// ---------------------------------------------------------------------------------------------

/// What a bounded text holds. Two texts of different kinds are different types, whatever their
/// bounds, so a host is never passed where a secret's name is expected.
pub const TextKind = enum {
    computer_name,
    secret_name,
    host,
    env_var,
    label,
    url,
    path,
    secret_value,
    placeholder,
    ssh_alias,
    ssh_user,
    ssh_command,
    record_lines,
    receipt_title,
    fact,
    chunk,
    rule_id,
    rule_method,
    rule_path,
    rule_reason,
    tool_kind,
    extension_id,
    manifest,
    manifest_reason,
    manifest_field,
    panel_id,
    guest_path,
    service_name,
    field_key,
    field_value,
    preview_key,
    record_search,
};

/// Text of kind `kind`, of at most `max` bytes, held in place. Bytes past `len` are always zero.
pub fn Text(comptime max: u16, comptime kind: TextKind) type {
    return struct {
        const Self = @This();
        pub const capacity = max;
        pub const text_kind: TextKind = kind;
        pub const max_encoded_size = 2 + @as(usize, max);

        len: u16 = 0,
        bytes: [max]u8 = @splat(0),

        pub fn init(s: []const u8) error{TooLong}!Self {
            if (s.len > max) return error.TooLong;
            var out: Self = undefined;
            out.len = @intCast(s.len);
            @memcpy(out.bytes[0..s.len], s);
            @memset(out.bytes[s.len..], 0);
            return out;
        }

        pub fn slice(self: *const Self) []const u8 {
            return self.bytes[0..self.len];
        }

        /// The text, or null when its length is past its bound. For values not yet validated.
        pub fn checkedSlice(self: *const Self) ?[]const u8 {
            if (self.len > max) return null;
            return self.bytes[0..self.len];
        }

        pub fn eql(a: *const Self, b: *const Self) bool {
            return std.mem.eql(u8, a.slice(), b.slice());
        }

        pub fn encodeWire(self: *const Self, w: anytype) EncodeError!void {
            try writeInt(w, u16, self.len);
            try w.writeAll(self.slice());
        }

        pub fn decodeWire(out: *Self, r: *Reader) DecodeError!void {
            const len = try r.int(u16);
            if (len > max) return error.TooLong;
            const bytes = try r.take(len);
            @memcpy(out.bytes[0..len], bytes);
            @memset(out.bytes[len..], 0);
            out.len = len;
        }
    };
}

/// At most `max` items of `T`, held in place. Only the first `len` items are meaningful.
pub fn List(comptime T: type, comptime max: u16) type {
    return struct {
        const Self = @This();
        pub const capacity = max;
        pub const Item = T;
        pub const max_encoded_size = 2 + @as(usize, max) * maxEncodedSize(T);

        len: u16 = 0,
        items: [max]T = undefined,

        pub fn slice(self: *Self) []T {
            return self.items[0..self.len];
        }

        pub fn constSlice(self: *const Self) []const T {
            return self.items[0..self.len];
        }

        /// The items, or null when the length is past the bound. For values not yet validated.
        pub fn checkedSlice(self: *const Self) ?[]const T {
            if (self.len > max) return null;
            return self.items[0..self.len];
        }

        pub fn isFull(self: *const Self) bool {
            return self.len >= max;
        }

        pub fn append(self: *Self, item: T) error{Full}!void {
            if (self.len >= max) return error.Full;
            self.items[self.len] = item;
            self.len += 1;
        }

        /// Adds an item to a list the caller knows has room.
        pub fn appendAssumeCapacity(self: *Self, item: T) void {
            std.debug.assert(self.len < max);
            self.items[self.len] = item;
            self.len += 1;
        }

        /// Removes the item at `index`, keeping the order of the others.
        pub fn orderedRemove(self: *Self, index: usize) void {
            std.debug.assert(index < self.len);
            std.mem.copyForwards(T, self.items[index .. self.len - 1], self.items[index + 1 .. self.len]);
            self.len -= 1;
        }

        pub fn encodeWire(self: *const Self, w: anytype) EncodeError!void {
            try writeInt(w, u16, self.len);
            for (self.constSlice()) |*item| try encode(w, T, item);
        }

        pub fn decodeWire(out: *Self, r: *Reader) DecodeError!void {
            const len = try r.int(u16);
            if (len > max) return error.TooLong;
            out.len = 0;
            for (0..len) |i| try decodeInto(T, r, &out.items[i]);
            out.len = len;
        }
    };
}

/// The texts of the protocol, each with its bound. Validation refuses anything longer.
pub const ComputerName = Text(32, .computer_name);
pub const SecretName = Text(63, .secret_name);
pub const Host = Text(253, .host);
pub const EnvVar = Text(63, .env_var);
pub const Label = Text(63, .label);
pub const Url = Text(3072, .url);
pub const Path = Text(1024, .path);
pub const SecretValue = Text(4096, .secret_value);
/// What a computer sees in place of an attached secret.
pub const Placeholder = Text(40, .placeholder);
pub const SshAlias = Text(64, .ssh_alias);
pub const SshUser = Text(32, .ssh_user);
pub const SshCommand = Text(256, .ssh_command);
/// A page of record lines.
pub const RecordText = Text(60000, .record_lines);
pub const ReceiptTitle = Text(128, .receipt_title);
pub const FactText = Text(512, .fact);
/// One part of an answer sent in several messages: the whole state, an export's text, or the JSON
/// text of a panel read.
pub const ChunkBytes = Text(60000, .chunk);
/// A rule's id: what a refusal and the record name it by.
pub const RuleId = Text(64, .rule_id);
/// A request's method, as a rule matches it and an ask line shows it: capital letters.
pub const RuleMethod = Text(16, .rule_method);
/// A path prefix a rule matches, or a held request's path as an ask line shows it.
pub const RulePath = Text(256, .rule_path);
/// What a refusal by a rule says, in plain words.
pub const RuleReason = Text(200, .rule_reason);
/// The kind of a tool a model call turns on, in the provider's word (`web_search_20250305`), or
/// the part of one a rule matches.
pub const ToolKind = Text(64, .tool_kind);
/// The id of an extension (`extensions.manifest.validId`).
pub const ExtensionId = Text(64, .extension_id);
/// The bytes of an extension's manifest, as an import carries them: one byte less than the
/// largest manifest an extension may have (`extensions.manifest.limits.manifest_bytes`), the
/// most a text holds.
pub const ManifestBytes = Text(65535, .manifest);
/// Why a manifest was refused, as `extensions.manifest.reasonName` names it: `badHost`.
pub const ManifestReason = Text(32, .manifest_reason);
/// Where a manifest was refused, as a path into it: `presets.hosts[2]`.
pub const ManifestField = Text(96, .manifest_field);
/// The id of a panel of an extension: the `id` its spec gives, or the name of its file
/// (`extensions.manifest.Panel.name`).
pub const PanelId = Text(64, .panel_id);
/// A path in a computer, relative to its user's home: one or more names separated by `/`, none
/// empty, `.` or `..`, none starting with `-`, no control byte, and not under `.ravine`, the
/// import's own working folder (`input.validGuestPath`).
pub const GuestPath = Text(255, .guest_path);
pub const secret_hosts_max = 8;
pub const SecretHosts = List(Host, secret_hosts_max);
/// The label you give a service granted to a computer (`ollama`): 1 to 32 of `a-z`, `0-9` and
/// `-`, starting with a letter. A claim: the port is the fact.
pub const ServiceName = Text(32, .service_name);
/// A top-level key of a request's JSON body that a rule matches (`model`).
pub const FieldKey = Text(64, .field_key);
/// A value a rule matches a body's field against.
pub const FieldValue = Text(64, .field_value);
/// The most services one computer is granted at once.
pub const services_max = 8;
/// The most values one field match names.
pub const field_values_max = 8;

// ---------------------------------------------------------------------------------------------
// Words of the state
// ---------------------------------------------------------------------------------------------

pub const NetworkMode = enum(u8) { open = 1, limited = 2, closed = 3 };
pub const ComputerState = enum(u8) {
    setting_up = 1,
    stopped = 2,
    starting = 3,
    running = 4,
    stopping = 5,
    pausing = 6,
    paused = 7,
    resuming = 8,
    dropping = 9,
    restoring = 10,
    /// The engine does not know whether the computer runs: a start or a stop gave up on its
    /// deadline. It stays so until its helper is seen gone, or a stop proves it.
    not_observed = 11,
};
/// Why a computer is paused that nobody asked to pause: the disk of the machine it runs on had no
/// room for what its programs wrote, or failed in another way.
pub const PauseCause = enum(u8) { disk_full = 1, disk_failed = 2 };
/// What a port of your Mac reaches: a sign-in's one-shot callback, a forward to one port of the
/// computer, or the computer's preview proxy (`guest_port` 0), at most one per computer.
pub const PortKind = enum(u8) { oneshot_callback = 1, forward = 2, preview = 3 };
/// Who granted a port: a sign-in link you approved, you by `ports.open`, or a pre-grant of yours
/// that covers a port the computer listens on.
pub const PortGrantedBy = enum(u8) { link = 1, you = 2, pre_grant = 3 };
pub const PortState = enum(u8) { opening = 1, open = 2, closing = 3 };
/// `cancelled`: the computer that asked stopped, was restored, exited or was closed before the
/// link was answered.
pub const LinkOutcome = enum(u8) { approved = 1, denied = 2, expired = 3, cancelled = 4 };
/// How an operation ended. A failure carries its name.
pub const OperationOutcome = union(enum(u8)) { done: void = 1, failed: ErrorCode = 2 };
pub const OperationKind = enum(u8) {
    setup = 1,
    start = 2,
    stop = 3,
    pause = 4,
    @"resume" = 5,
    drop = 6,
    set_mode = 7,
    allow_host = 8,
    revoke_host = 9,
    attach_secret = 10,
    detach_secret = 11,
    delete_secret = 12,
    create_checkpoint = 13,
    restore_checkpoint = 14,
    fork = 15,
    open_link = 16,
    open_port = 17,
    close_port = 18,
    read_host = 19,
    unread_host = 20,
    change_rules = 21,
    answer_ask = 22,
    install_extension = 23,
    disable_extension = 24,
    enable_extension = 25,
    /// A file or a folder of your Mac copied into a computer, asked for or a setup's copy-in.
    import_files = 26,
    grant_service = 27,
    revoke_service = 28,
};

pub const RuleAction = enum(u8) { allow = 1, hold = 2, deny = 3 };

/// Which tools a model call turns on that the provider runs a rule matches
/// (`tools-the-provider-runs`). `none`: the rule matches requests, by host, method and path, and
/// no tool. Any other: the rule matches only the tools a read model call to its host turns on,
/// and names no method or path.
pub const ToolMatch = union(enum(u8)) {
    none: void = 1,
    /// Every tool the provider runs. A tool of a kind Ravine does not know, or whose kind could
    /// not be read, is matched only by a rule that holds or denies: no allow ever lets it through.
    any: void = 2,
    /// A tool whose kind is exactly this text.
    equals: ToolKind = 3,
    /// A tool whose kind begins with this text: `web_search_` matches `web_search_20250305`.
    versioned_prefix: ToolKind = 4,

    pub fn eql(a: *const ToolMatch, b: *const ToolMatch) bool {
        return switch (a.*) {
            .none => switch (b.*) {
                .none => true,
                .any, .equals, .versioned_prefix => false,
            },
            .any => switch (b.*) {
                .any => true,
                .none, .equals, .versioned_prefix => false,
            },
            .equals => |*x| switch (b.*) {
                .equals => |*y| x.eql(y),
                .none, .any, .versioned_prefix => false,
            },
            .versioned_prefix => |*x| switch (b.*) {
                .versioned_prefix => |*y| x.eql(y),
                .none, .any, .equals => false,
            },
        };
    }
};

/// A channel you granted a computer to `127.0.0.1:port` of your Mac (`host-service-channel`).
/// `grant` is the grant's id: the number of the policy that made it, so a revoke then a grant of
/// the same port is a grant of its own, with another id.
pub const ServiceGrant = struct {
    port: u16,
    name: ServiceName,
    grant: u64,

    pub fn eql(a: *const ServiceGrant, b: *const ServiceGrant) bool {
        return a.port == b.port and a.name.eql(&b.name) and a.grant == b.grant;
    }
};

/// How a field match compares the value a body's field holds with each value the rule names.
pub const FieldOp = enum(u8) { equals = 1, prefix = 2, suffix = 3 };

/// A top-level field of a request's JSON body a service rule matches (`operation-of-a-request`):
/// its value compared, by `op`, with each of `values`. An allow matches only a field read as one
/// string that compares true with one of them; a hold or a deny matches unless the field is read
/// as one string that compares true with none.
pub const FieldMatch = struct {
    key: FieldKey,
    op: FieldOp,
    values: List(FieldValue, field_values_max),

    pub fn eql(a: *const FieldMatch, b: *const FieldMatch) bool {
        if (!a.key.eql(&b.key) or a.op != b.op or a.values.len != b.values.len) return false;
        for (a.values.constSlice(), b.values.constSlice()) |*x, *y| {
            if (!x.eql(y)) return false;
        }
        return true;
    }
};

/// A rule of a computer, as data (`rules-are-data`): what it does, the host it names, and, on a
/// request Ravine reads, the method and the path prefix it names, empty when it names none, or
/// the tools a model call turns on that it matches.
pub const Rule = struct {
    id: RuleId,
    action: RuleAction,
    host: Host,
    method: RuleMethod,
    path: RulePath,
    reason: RuleReason,
    tool: ToolMatch = .none,
    /// The extension that brought the rule, empty for a rule you added: disabling the extension
    /// takes out its rules and no other.
    extension: ExtensionId = .{},
    /// The port of a service on your Mac the rule matches calls to; 0 for a rule on the network.
    /// A service rule names no host and no tool: it decides only the calls on its service's
    /// channel, and no rule on the network decides one of them.
    service: u16 = 0,
    /// The field of a call's JSON body a service rule matches, with its method and path.
    field: ?FieldMatch = null,

    /// Whether two rules are the same in every field.
    pub fn eql(a: *const Rule, b: *const Rule) bool {
        return a.id.eql(&b.id) and a.action == b.action and a.host.eql(&b.host) and a.method.eql(&b.method) and
            a.path.eql(&b.path) and a.reason.eql(&b.reason) and a.tool.eql(&b.tool) and a.extension.eql(&b.extension) and
            a.service == b.service and fieldEql(&a.field, &b.field);
    }

    fn fieldEql(a: *const ?FieldMatch, b: *const ?FieldMatch) bool {
        if (a.*) |*x| {
            if (b.*) |*y| return x.eql(y);
            return false;
        }
        return b.* == null;
    }
};

pub const RuleRow = struct { computer: ComputerId, rule: Rule };

/// An extension installed on a computer (`import-then-install`): the digest of the manifest
/// whose grants were confirmed when it was last installed or enabled, and whether its rules are
/// on the computer now. A computer has at most one row per extension.
pub const ExtensionRow = struct { computer: ComputerId, id: ExtensionId, digest: [32]u8, enabled: bool };
pub const ExtensionRowRef = struct { computer: ComputerId, id: ExtensionId };

/// How you answer one line of an ask (`held-requests-and-asks`).
pub const AskAction = enum(u8) { allow_once = 1, allow_and_add = 2, deny = 3, always_deny = 4 };

/// Where a line of an ask is. `held`: a request waits for your answer. `not_answered`: it ended
/// unanswered, at Ravine's limit or because its program left; the line stays open so the same
/// request sent again passes once you allow it. `answered`: your answer is on its way to the
/// helper, or waits for a copy of the request. A line whose yes was spent or refused closes.
pub const AskLineStatus = enum(u8) { held = 1, not_answered = 2, answered = 3 };

/// One line of a computer's open ask: one request or connection held, by its fingerprint.
pub const AskLineRow = struct {
    computer: ComputerId,
    fingerprint: [32]u8,
    /// The engine's number of the line for this fingerprint: a line done opens the next.
    line: u32,
    host: Host,
    /// The port it goes to. For a request Ravine read, 0 is port 443, and all an older helper
    /// says: an empty method, not the port, tells a connection held whole.
    port: u16,
    method: RuleMethod,
    path: RulePath,
    /// The SHA-256 of a read request's body: a yes allows that body alone.
    body_sha256: ?[32]u8,
    /// The rule version the request was held under.
    rule_version: u64,
    status: AskLineStatus,
    answer: ?AskAction,
    /// Copies of the request held on this line since it opened: a burst groups on one line.
    copies: u16,
    /// The computer's ask revision once this line was raised or changed (`ask_revision`).
    revision: u64,
    /// The id of the rule that holds the request; empty when asking on unlisted hosts holds it.
    rule: RuleId = .{},
    /// The kind of the tool a tool rule holds the model call for (`tools-the-provider-runs`);
    /// empty when a rule on the request holds it, or the tool's kind could not be read.
    tool: ToolKind = .{},
    /// The port of the service on your Mac a held call goes to; 0 for a request on the network.
    /// A line of a service names no host, and is answered only Allow once or Deny.
    service: u16 = 0,
};
pub const ClientRole = enum(u8) { command = 1, app = 2, recorder = 3 };
pub const ExportFormat = enum(u8) { markdown = 1, jsonl = 2, bundle = 3 };

/// The rows a client sees. The engine's tables hold these same rows.
pub const ComputerRow = struct {
    id: ComputerId,
    name: ComputerName,
    state: ComputerState,
    network_mode: NetworkMode,
    last_checkpoint: ?CheckpointId,
    /// The computer this one was forked from and the checkpoint of it the fork was made from; both
    /// null for a computer set up from nothing. The source may be dropped since.
    parent_computer: ?ComputerId,
    parent_checkpoint: ?CheckpointId,
    /// The operation that holds this computer, if any.
    op: ?OperationId,
    hosts: List(Host, 64),
    /// The hosts whose encrypted traffic the boundary ends and reads, in every mode. Reading is
    /// separate from allowing: in limited mode a read host still has to be in `hosts`.
    read_hosts: List(Host, 64),
    /// The generation of the helper last launched for this computer: each start launches the
    /// next. What a helper of another generation says of the computer changes nothing.
    helper_gen: u32,
    /// The number of the last policy you asked for: its network mode, hosts and attached
    /// secrets. Each change takes the next.
    policy_epoch: u64,
    /// The number of the last policy the computer's helper confirmed it applies.
    acked_epoch: u64,
    /// In limited mode, whether a host off the list is held for your answer
    /// (`limited-ask-unlisted-hosts`). Off when made.
    ask_unlisted: bool = false,
    /// The number of the computer's open ask as you last saw it: each line raised or changed
    /// takes the next, and an answer given to an older one is refused.
    ask_revision: u64 = 0,
    /// The services of your Mac the computer may reach, each on its own channel, in every
    /// network mode (`host-service-channel`). A grant is in the row once its helper applied it,
    /// and out of it from your revoke on. A fork starts with none.
    services: List(ServiceGrant, services_max) = .{},
    /// Why the computer is paused, when nobody asked for it: kept while an operation that may leave
    /// it paused holds it, and null once it runs again or stopped.
    pause_cause: ?PauseCause = null,
};

pub const SecretRow = struct {
    id: SecretId,
    name: SecretName,
    hosts: SecretHosts,
};

pub const AttachmentRow = struct {
    secret: SecretId,
    computer: ComputerId,
    env_var: EnvVar,
};

pub const LinkRow = struct {
    id: LinkId,
    computer: ComputerId,
    url: Url,
    callback_port: ?u16,
    requested_awake_ns: u64,
};

pub const PortRow = struct {
    id: PortId,
    computer: ComputerId,
    guest_port: u16,
    host_port: u16,
    kind: PortKind,
    state: PortState,
    /// The awake time a one-shot port closes at, whatever it forwarded by then.
    expires_awake_ns: u64,
    granted_by: PortGrantedBy,
};

/// A TCP port a program in a computer listens on, as the computer reports it: on every address,
/// or on loopback only.
pub const Listener = struct { port: u16, loopback_only: bool };
/// A computer's listener as the engine holds it. `passed`: you closed its port, or an open of it
/// asked in this run ended without the port open, so no pre-grant opens it again until you grant
/// it again or the computer stops listening on it.
pub const ListenerRow = struct { computer: ComputerId, port: u16, loopback_only: bool, passed: bool };
pub const ListenerState = struct { port: u16, loopback_only: bool, passed: bool };
/// The most listeners of one computer the engine holds: a report with more keeps the lowest
/// ports.
pub const listeners_per_computer_max = 32;
/// Every listener of one computer, whole.
pub const ListenerSet = struct { computer: ComputerId, rows: List(ListenerState, listeners_per_computer_max) };
/// The ports `first` to `last` of a computer, both included, `grant_port_min <= first <= last`.
pub const PortRange = struct { computer: ComputerId, first: u16, last: u16 };
/// The lowest port a pre-grant may cover: below it are the ports only root binds, which a
/// computer's agent never reports as listeners.
pub const grant_port_min: u16 = 1024;

pub const OperationRow = struct {
    id: OperationId,
    computer: ?ComputerId,
    kind: OperationKind,
};

// ---------------------------------------------------------------------------------------------
// Calls: ten groups, named by mechanism
// ---------------------------------------------------------------------------------------------

pub const Group = enum(u8) {
    engine = 1,
    computers = 2,
    network = 3,
    secrets = 4,
    checkpoints = 5,
    links = 6,
    ports = 7,
    record = 8,
    receipts = 9,
    extensions = 10,
    panels = 11,
};

pub const ComputerRef = struct { computer: ComputerId };
pub const ComputerFilter = struct { computer: ?ComputerId };
pub const SecretRef = struct { secret: SecretId };
pub const LinkRef = struct { link: LinkId };
pub const PortRef = struct { port: PortId };
/// The key a preview's proxy asks for, as its helper made it.
pub const PreviewKeyText = Text(64, .preview_key);
/// What the engine says of an open preview's key. `none`: its helper is of before keys, and the
/// proxy serves any program of the Mac. `forgotten`: the engine started again since the preview
/// opened, and no longer knows; closed and opened again, it has a key the engine knows.
pub const PreviewKey = union(enum(u8)) { key: PreviewKeyText = 1, none: void = 2, forgotten: void = 3 };
pub const SessionRef = struct { session: SessionId };

pub const Follow = struct { history: HistoryId, after: EventSeq };
/// What to copy from your Mac into a computer, once (`files-imported-from-your-mac`).
pub const ImportSpec = struct {
    /// The file or folder on your Mac: an absolute path.
    source: Path,
    /// Where it lands in the computer, relative to its user's home.
    dest: GuestPath,
    /// Send Git-ignored files too.
    include_ignored: bool,
    /// Send env files too: `.env`, `.env.*` and `.envrc`.
    include_env: bool,
    /// Rewrite SSH Git remotes to HTTPS in the copy.
    https_remotes: bool,
};
/// `copy_in`, when set, is imported once the computer is set up and started.
pub const Setup = struct { name: ComputerName, network_mode: NetworkMode, copy_in: ?ImportSpec = null };
pub const ImportFiles = struct { computer: ComputerId, spec: ImportSpec };
pub const SetMode = struct { computer: ComputerId, mode: NetworkMode };
pub const HostChange = struct { computer: ComputerId, host: Host };
/// A grant of `127.0.0.1:port` of your Mac to a computer, under the label `name`.
pub const ServiceGrantChange = struct { computer: ComputerId, port: u16, name: ServiceName };
/// A service granted to a computer, by its port.
pub const ServiceRef = struct { computer: ComputerId, port: u16 };
/// `value` travels only on the host socket and never enters the core (`mvp-api`).
pub const SecretAdd = struct { name: SecretName, allowed_hosts: SecretHosts, value: SecretValue };
pub const Attach = struct { secret: SecretId, computer: ComputerId, env_var: EnvVar };
pub const Detach = struct { secret: SecretId, computer: ComputerId };
pub const CheckpointCreate = struct { computer: ComputerId, label: ?Label };
pub const Restore = struct { computer: ComputerId, checkpoint: CheckpointId };
pub const Fork = struct { computer: ComputerId, checkpoint: CheckpointId, name: ComputerName };
pub const Diff = struct {
    computer: ComputerId,
    from: CheckpointId,
    to: CheckpointId,
    /// The rows to pass over, from the previous page; or `diff_gaps`.
    after: ?u32,
};
/// As `Diff.after`: not a page of rows but what the record is missing of the span. It is the one
/// read answered by another action's reply: that of `receipts.get`, its facts all of the kind `gap`
/// and `omitted_facts` how many more there are, its summary naming the two checkpoints and no time
/// or title.
///
/// A diff's reply has no room for it: a reader refuses a byte it does not know, so a field added to
/// `DiffList` would end every older client. A page no diff has is taken by an engine from before
/// this for one past the last row, answered with a `DiffList` of none, which says that the engine
/// cannot tell; an older client never asks for it.
///
/// Asked before the rows: with none missing then, every line of the span has come, and rows read
/// later are whole.
pub const diff_gaps: u32 = std.math.maxInt(u32);
pub const CheckpointsQuery = struct { computer: ComputerId, after: ?CheckpointId };
pub const SecretsQuery = struct { after: ?SecretId };
pub const LinksQuery = struct { after: ?LinkId };
pub const PortOpen = struct { computer: ComputerId, guest_port: u16, kind: PortKind };
pub const RuleAdd = struct { computer: ComputerId, rule: Rule };
pub const RuleRef = struct { computer: ComputerId, id: RuleId };
pub const AskUnlisted = struct { computer: ComputerId, on: bool };
/// Your answer to line `line` of the ask line for `fingerprint`, given on the ask at
/// `revision`.
pub const AskAnswer = struct { computer: ComputerId, fingerprint: [32]u8, line: u32, action: AskAction, revision: u64 };
/// A line of an ask set aside: one whose request ended unanswered, or whose answer was never
/// confirmed spent. It closes; the same request sent again opens a new line.
pub const AskDismiss = struct { computer: ComputerId, fingerprint: [32]u8, line: u32 };
/// A change of a computer's rules: a rule added or removed, or asking on unlisted hosts turned
/// on or off. Each is a policy change of its own.
pub const RulesChange = struct { computer: ComputerId, edit: RuleEdit };
pub const RuleEdit = union(enum(u8)) { add: Rule = 1, remove: RuleId = 2, ask_unlisted: bool = 3 };
/// Installs an imported or shipped extension on a computer, or enables one installed and
/// disabled there: everything its manifest brings that the computer lacks is added at once, in
/// one policy change. `shown_digest` is the digest of the manifest whose grants you were shown:
/// a manifest changed since is refused with `changed_since_shown`, so what is installed is what
/// was shown.
pub const ExtensionInstall = struct { computer: ComputerId, id: ExtensionId, shown_digest: [32]u8 };
/// An extension on one computer: disabling takes its rules out of the computer, and leaves its
/// hosts.
pub const ExtensionOnComputer = struct { computer: ComputerId, id: ExtensionId };
pub const ExtensionRemove = struct { id: ExtensionId };
/// An extension's manifest, its grants and its files; with `computer`, what installing or
/// enabling it there would change.
pub const ExtensionInspect = struct { id: ExtensionId, computer: ?ComputerId };
/// A manifest to import (`importing-changes-nothing`): it is read and kept, and changes no
/// computer.
pub const ExtensionImport = struct { manifest: ManifestBytes };
/// An ask line closed: its yes spent, or refused.
pub const AskLineRef = struct { computer: ComputerId, fingerprint: [32]u8, line: u32, revision: u64 };
/// Which kinds of record lines a query returns: one bit per kind, all when null.
pub const RecordKind = enum(u6) {
    model_call = 0,
    tool_call = 1,
    file_change = 2,
    host_reached = 3,
    control = 4,
    gap = 5,
    report = 6,
};
/// The kind a stored record line names, as everything that reads the record sorts it: the
/// recorder's query bits, a receipt's sections and the command's marks. It names every kind
/// Ravine's own sources write: the recorder, the disk tap, the boundary and the engine. The app's
/// `RecordLineKind` (`app/Sources/RavineClient/RecordLine.swift`) holds the same names, which
/// `UIContractParityTests` reads from here.
pub const StoredKind = enum {
    model_call,
    tool_call,
    file_change,
    host_reached,
    control,
    /// Lines the recorder lost.
    gap,
    /// Changes the disk tap could not see.
    disk_gap,
    /// A source that said nothing when it should have.
    silence,
    report,
    /// The recorder's marks of where a count opens and ends.
    mark,
    /// Who called the engine, as the recorder writes it.
    caller,
    /// Where the engine keeps its keys, as the recorder writes it.
    keychain_store,
    /// A host the boundary saw named for the first time.
    first_seen_host,
    /// A name the boundary looked up.
    lookup,
    /// A TLS handshake the boundary could not complete.
    handshake_failed,
    /// A request the boundary refused to send.
    request_refused,
    /// A credential that is not the computer's own, sent to a secret's host.
    foreign_credential,
    /// A placeholder the boundary swapped for its secret.
    secret_swapped,
    /// A secret's placeholder the boundary saw and did not swap.
    placeholder_seen,
    /// A request the boundary sent.
    request,
    /// A reply the boundary refused to pass on.
    reply_refused,
    /// A request whose body the boundary sent without reading it.
    request_body_not_read,
    /// A reply the boundary cut short.
    reply_cut,
    /// A secret's value the boundary removed from a reply before the computer read it.
    secret_removed,
    /// A reply the boundary passed on.
    reply,
    /// A reply the boundary changed before passing it on.
    reply_rewritten,
    /// A WebSocket the boundary carried, and what of it the boundary did not read.
    websocket,
    /// A request or connection the boundary held for your answer.
    held,
    /// A held request that ended without going on: at Ravine's limit, by its program, by a stop,
    /// or by a rule.
    hold_ended,
    /// A yes the boundary spent on the request it let through.
    yes_spent,
    /// A yes of yours the boundary had no room to keep: not spent, the same request takes it again.
    yes_not_kept,
    /// A host the boundary connected to again for a request it let through.
    host_reconnected,
    /// A host the boundary could not reach for a request it let through, and why.
    host_not_reached,
    /// A request whose body stopped on its way to its host, and why.
    request_cut,
    /// A host the boundary reached, as records of the first version name it.
    network,
    /// A connection on a computer's channel to a service of your Mac: opened under a grant, or
    /// refused (no preamble, a port not granted, a grant revoked).
    service,
    /// A call on a channel to a service of your Mac, as the boundary decided it, written before
    /// any byte of it reaches the service.
    service_call,
    /// A header the boundary set on a call to a service of your Mac (`Host`).
    header_set,
    /// Headers the boundary removed from a call to a service of your Mac (`Origin`).
    header_removed,
    /// A service of your Mac the boundary connected to again for a call: it had closed its side.
    service_reconnected,
    /// A `disk_gap` line whose reason is no loss (`diskGapIsLoss`): the log a kernel found at its start
    /// and wrote back.
    log_written_back,
    /// The name of an engine event (`Event`).
    event,
    /// Any other name, as a source wrote it.
    other,

    /// The kind `name` names. An engine event's name is `.event` whoever wrote it: `shown` says
    /// whether such a line is a fact.
    pub fn of(name: []const u8) StoredKind {
        if (std.meta.stringToEnum(StoredKind, name)) |k| switch (k) {
            .model_call, .tool_call, .file_change, .host_reached, .control, .gap, .disk_gap, .silence, .report => return k,
            .mark, .caller, .keychain_store, .first_seen_host, .lookup, .handshake_failed => return k,
            .request_refused, .foreign_credential, .secret_swapped, .placeholder_seen, .request, .reply_refused => return k,
            .request_body_not_read, .reply_cut, .secret_removed, .reply, .reply_rewritten, .websocket, .network => return k,
            .held, .hold_ended, .yes_spent, .yes_not_kept, .host_reconnected, .host_not_reached, .request_cut => return k,
            .service, .service_call, .header_set, .header_removed, .service_reconnected => return k,
            // These name no stored kind: a line that writes them is read as any other name.
            .log_written_back, .event, .other => return .other,
        };
        if (std.meta.stringToEnum(std.meta.Tag(Event), name) != null) return .event;
        return .other;
    }

    /// The kind of the stored line `line`, which names the kind `name`: a line of the disk's gaps is one
    /// only when its reason is a loss.
    pub fn ofLine(name: []const u8, line: []const u8) StoredKind {
        const k = of(name);
        if (!std.mem.eql(u8, name, "disk_gap")) return k;
        const key = "\"reason\":\"";
        const at = (std.mem.indexOf(u8, line, key) orelse return k) + key.len;
        const end = std.mem.indexOfScalarPos(u8, line, at, '"') orelse return k;
        return k.ofReason(line[at..end]);
    }

    /// The kind of a line of kind `k` whose field `reason` is `reason`.
    pub fn ofReason(k: StoredKind, reason: ?[]const u8) StoredKind {
        return switch (k) {
            .disk_gap => if (diskGapIsLoss(reason orelse return k)) k else .log_written_back,
            .model_call, .tool_call, .file_change, .host_reached, .control, .gap, .silence, .report => k,
            .mark, .caller, .keychain_store, .first_seen_host, .lookup, .handshake_failed, .log_written_back, .event, .other => k,
            .request_refused, .foreign_credential, .secret_swapped, .placeholder_seen, .request, .reply_refused => k,
            .request_body_not_read, .reply_cut, .secret_removed, .reply, .reply_rewritten, .websocket, .network => k,
            .held, .hold_ended, .yes_spent, .yes_not_kept, .host_reconnected, .host_not_reached, .request_cut => k,
            .service, .service_call, .header_set, .header_removed, .service_reconnected => k,
        };
    }

    /// Whether a `disk_gap` line of `reason` says that changes of the disk may be missing. The helper's
    /// observer names its reasons (`GapReason`), and a reason no reader knows is a loss.
    pub fn diskGapIsLoss(reason: []const u8) bool {
        return !std.mem.eql(u8, reason, "written_back");
    }

    /// The bit a query asks for this kind by. Reports are one kind whatever they name, and every
    /// name that is not one of the six kinds of fact is `control`, as records always held: the
    /// boundary's own kinds and the first version's `network` among them.
    pub fn queryKind(k: StoredKind, is_report: bool) RecordKind {
        if (is_report) return .report;
        return switch (k) {
            .model_call => .model_call,
            .tool_call => .tool_call,
            .file_change => .file_change,
            .host_reached => .host_reached,
            .gap, .disk_gap, .silence => .gap,
            .control, .report, .mark, .caller, .keychain_store, .first_seen_host, .lookup, .handshake_failed, .event, .other => .control,
            .log_written_back => .control,
            .request_refused, .foreign_credential, .secret_swapped, .placeholder_seen, .request, .reply_refused => .control,
            .request_body_not_read, .reply_cut, .secret_removed, .reply, .reply_rewritten, .websocket, .network => .control,
            .held, .hold_ended, .yes_spent, .yes_not_kept, .host_reconnected, .host_not_reached, .request_cut => .control,
            .service, .service_call, .header_set, .header_removed, .service_reconnected => .control,
        };
    }

    /// What a line of this kind is shown as. Who said it comes first: a report is a report
    /// whatever its kind. A fact that names a kind no reader knows, or an engine event's name
    /// from a source that is not the engine, is never shown as a fact (`never-shown-as-a-fact`).
    pub fn shown(k: StoredKind, is_report: bool, from_engine: bool) Shown {
        if (is_report) return .report;
        return switch (k) {
            .gap, .disk_gap, .silence => .gap,
            .model_call, .tool_call, .file_change, .host_reached, .control => .fact,
            .mark, .caller, .keychain_store, .first_seen_host, .lookup, .handshake_failed, .log_written_back => .fact,
            .request_refused, .foreign_credential, .secret_swapped, .placeholder_seen, .request, .reply_refused => .fact,
            .request_body_not_read, .reply_cut, .secret_removed, .reply, .reply_rewritten, .websocket, .network => .fact,
            .held, .hold_ended, .yes_spent, .yes_not_kept, .host_reconnected, .host_not_reached, .request_cut => .fact,
            .service, .service_call, .header_set, .header_removed, .service_reconnected => .fact,
            .event => if (from_engine) .fact else .report,
            .report, .other => .report,
        };
    }
};
/// What a stored line is shown as: something Ravine saw, something a program said, or the
/// record's own word that something is missing.
pub const Shown = enum { fact, report, gap };
/// Whether a query returns facts Ravine saw, reports from inside the computer, or both.
pub const RecordIs = enum(u8) { all = 1, fact = 2, report = 3 };
pub const RecordQuery = struct {
    /// The computer whose record is read, or the engine's own record when null.
    computer: ?ComputerId,
    since_ns: ?i64,
    until_ns: ?i64,
    kinds: ?u64,
    is: RecordIs,
    limit: ?u32,
    /// The line to continue after, from the previous page.
    after_seq: ?u64,
};
/// Substring filter for `record.browse` (matched case-insensitively on ASCII bytes of stored lines).
pub const RecordSearchText = Text(256, .record_search);
/// Newest-first disk paging and substring search over a record (`record.browse`, protocol v10).
pub const RecordBrowse = struct {
    /// The computer whose record is read, or the engine's own record when null.
    computer: ?ComputerId,
    since_ns: ?i64,
    until_ns: ?i64,
    kinds: ?u64,
    is: RecordIs,
    limit: ?u32,
    /// Exclusive lower bound: only lines with `seq > after_seq`.
    after_seq: ?u64,
    /// Exclusive upper bound: only lines with `seq < before_seq` (null starts from newest).
    before_seq: ?u64,
    /// Optional case-insensitive substring filter applied on disk.
    search: ?RecordSearchText,
};
/// One page returned by `record.browse`: matching lines (ascending by `seq`), cursor to continue
/// scanning older lines, and exact on-disk totals for the scope.
pub const RecordBrowseLines = struct {
    lines: RecordText,
    next_before_seq: ?u64,
    total_lines: u64,
    report_count: u64,
};
/// Reads the matcher's opinions for one computer, stored apart from its record (`opinions.jsonl`).
pub const OpinionsQuery = struct {
    computer: ComputerId,
    limit: ?u32,
    /// The 1-based line number in `opinions.jsonl` to continue after, from the previous page.
    after_line: ?u64,
};
pub const ReceiptsList = struct { computer: ComputerId, since_ns: ?i64, until_ns: ?i64, after: ?ReceiptId };
/// The span from `from` to `to`, a checkpoint taken of `computer`. `from` is a checkpoint taken
/// of `computer` before `to`, or one taken of a computer `computer` was forked from, at any
/// depth, at or before the checkpoint that fork was made from.
pub const ReceiptBetween = struct { computer: ComputerId, from: CheckpointId, to: CheckpointId };
pub const ReceiptGet = union(enum(u8)) { by_id: ReceiptId = 1, between: ReceiptBetween = 2 };
pub const ReceiptExport = struct {
    /// The receipt exported: one named by its id, or the span between two checkpoints.
    target: ReceiptGet,
    format: ExportFormat,
    include_record: bool,
    include_diffs: bool,
    dest_path: ?Path,
};

// A call is a mutating call or a read, and each has a type of its own: a `request` carries a
// `MutationCall` and a `read` a `ReadCall`, so neither can hold the other once it is decoded.
// Each keeps the number of its group and of its action, so the bytes of a call are the same
// whichever of the two types wrote them, and bytes of the other kind are refused as an unknown
// tag.

pub const EngineRead = union(enum(u8)) { status: void = 1, snapshot: void = 2 };
pub const ComputersMutation = union(enum(u8)) {
    setup: Setup = 1,
    start: ComputerRef = 4,
    stop: ComputerRef = 5,
    pause: ComputerRef = 6,
    @"resume": ComputerRef = 7,
    drop: ComputerRef = 8,
    import: ImportFiles = 10,
};
pub const ComputersRead = union(enum(u8)) { list: void = 2, get: ComputerRef = 3, ssh_info: ComputerRef = 9 };
pub const NetworkMutation = union(enum(u8)) {
    set_mode: SetMode = 1,
    allow_host: HostChange = 2,
    revoke_host: HostChange = 3,
    read_host: HostChange = 5,
    unread_host: HostChange = 6,
    add_rule: RuleAdd = 7,
    remove_rule: RuleRef = 8,
    ask_unlisted: AskUnlisted = 9,
    answer_ask: AskAnswer = 10,
    dismiss_ask: AskDismiss = 13,
    grant_service: ServiceGrantChange = 14,
    revoke_service: ServiceRef = 15,
};
pub const NetworkRead = union(enum(u8)) { list_hosts: ComputerRef = 4, list_rules: ComputerRef = 11, list_asks: ComputerFilter = 12 };
pub const SecretsMutation = union(enum(u8)) { add: SecretAdd = 1, attach: Attach = 3, detach: Detach = 4, delete: SecretRef = 5 };
pub const SecretsRead = union(enum(u8)) { list: SecretsQuery = 2 };
pub const CheckpointsMutation = union(enum(u8)) { create: CheckpointCreate = 1, restore: Restore = 3, fork: Fork = 4 };
pub const CheckpointsRead = union(enum(u8)) { list: CheckpointsQuery = 2, diff: Diff = 5 };
pub const LinksMutation = union(enum(u8)) { approve: LinkRef = 2, deny: LinkRef = 3 };
pub const LinksRead = union(enum(u8)) { list_pending: LinksQuery = 1 };
pub const PortsMutation = union(enum(u8)) { open: PortOpen = 2, close: PortRef = 3, grant: PortRange = 4, revoke: PortRange = 5 };
/// `preview_key`: what an open preview asks for before it serves anyone, for who shows it. It is in
/// no row, event or snapshot: this read is the one way out of the engine for a key.
pub const PortsRead = union(enum(u8)) { list: ComputerFilter = 1, preview_key: PortRef = 6 };
/// A null computer reads the engine's own record, which holds every event.
pub const RecordRead = union(enum(u8)) { query: RecordQuery = 1, head: ComputerFilter = 2, verify: ComputerFilter = 3, opinions: OpinionsQuery = 4, browse: RecordBrowse = 5 };
pub const ReceiptsRead = union(enum(u8)) {
    list: ReceiptsList = 1,
    get: ReceiptGet = 2,
    @"export": ReceiptExport = 3,
};
pub const ExtensionsMutation = union(enum(u8)) {
    install: ExtensionInstall = 1,
    disable: ExtensionOnComputer = 2,
    enable: ExtensionInstall = 3,
    remove: ExtensionRemove = 4,
};
/// `import` changes no state: the engine reads the manifest and keeps it, and the core never
/// sees it, so it takes no number of a session.
pub const ExtensionsRead = union(enum(u8)) {
    list: void = 5,
    inspect: ExtensionInspect = 6,
    import: ExtensionImport = 7,
};
/// The screen a panel is shown on (`panels.spec.Where`).
pub const PanelWhere = enum(u8) { traffic = 1, computer = 2, overview = 3 };
/// Every panel of every extension the engine knows, or those of one screen.
pub const PanelsList = struct { where: ?PanelWhere };
/// One panel of an extension, over a computer's record.
pub const PanelShow = struct { computer: ComputerId, extension: ExtensionId, panel: PanelId };
pub const PanelsRead = union(enum(u8)) { list: PanelsList = 1, show: PanelShow = 2 };

/// A call that changes the state: the only kind that is an input of the core.
pub const MutationCall = union(enum(u8)) {
    computers: ComputersMutation = 2,
    network: NetworkMutation = 3,
    secrets: SecretsMutation = 4,
    checkpoints: CheckpointsMutation = 5,
    links: LinksMutation = 6,
    ports: PortsMutation = 7,
    extensions: ExtensionsMutation = 10,
};

/// A call answered from the state as of the last flushed input, which it never changes.
pub const ReadCall = union(enum(u8)) {
    engine: EngineRead = 1,
    computers: ComputersRead = 2,
    network: NetworkRead = 3,
    secrets: SecretsRead = 4,
    checkpoints: CheckpointsRead = 5,
    links: LinksRead = 6,
    ports: PortsRead = 7,
    record: RecordRead = 8,
    receipts: ReceiptsRead = 9,
    extensions: ExtensionsRead = 10,
    panels: PanelsRead = 11,
};

/// The body of a `request`: the mutating call, and the history its session belongs to. A session
/// of another history is refused as `session_evicted`, so a session id of a rebuilt engine never
/// stands for one of the history before.
pub const Request = struct {
    history: HistoryId,
    call: MutationCall,
};

/// The body of a `read`: the read, and the history the caller believes the engine is in.
pub const Read = struct {
    history: HistoryId,
    call: ReadCall,
};

comptime {
    // Both halves of a group carry the group's number, and no action's number or name is in
    // both: bytes written as one half never read as the other.
    for (.{ MutationCall, ReadCall }) |Half| {
        const half = @typeInfo(Half).@"union";
        for (half.field_names) |group| {
            if (@backingInt(@field(half.tag_type.?, group)) != @backingInt(@field(Group, group))) {
                @compileError("a group's number differs from `Group`: " ++ group);
            }
        }
    }
    const reads = @typeInfo(ReadCall).@"union";
    const mutations = @typeInfo(MutationCall).@"union";
    for (mutations.field_names, mutations.field_types) |group, Mutations| {
        const Reads = reads.field_types[std.mem.indexOfScalar(u8, &groupNumbers(ReadCall), @backingInt(@field(Group, group))).?];
        const m = @typeInfo(Mutations).@"union";
        const r = @typeInfo(Reads).@"union";
        for (m.field_names) |action| {
            for (r.field_names) |read| {
                if (std.mem.eql(u8, action, read) or @backingInt(@field(m.tag_type.?, action)) == @backingInt(@field(r.tag_type.?, read))) {
                    @compileError("an action is both a mutating call and a read: " ++ group ++ "." ++ action);
                }
            }
        }
    }
}

/// The group numbers of a half of the calls, in the order of its fields.
fn groupNumbers(comptime Half: type) [@typeInfo(Half).@"union".field_names.len]u8 {
    const u = @typeInfo(Half).@"union";
    var out: [u.field_names.len]u8 = undefined;
    for (u.field_names, 0..) |name, i| out[i] = @backingInt(@field(u.tag_type.?, name));
    return out;
}

// ---------------------------------------------------------------------------------------------
// Replies, events and other message bodies
// ---------------------------------------------------------------------------------------------

pub const ComputerAccepted = struct { op: OperationId, computer: ComputerId };
pub const SecretAccepted = struct { secret: SecretId, name: SecretName, allowed_hosts: SecretHosts };
pub const AttachmentAccepted = struct { op: OperationId, secret: SecretId, computer: ComputerId, placeholder: Placeholder };
pub const CheckpointAccepted = struct { op: OperationId, checkpoint: CheckpointId };
pub const LinkAccepted = struct { op: OperationId, link: LinkId };
pub const LinkCallbackAccepted = struct { op: OperationId, link: LinkId, port: PortId, host_port: u16 };
pub const PortAccepted = struct { op: OperationId, port: PortId, host_port: u16 };

/// What an accepted mutating call returns: what its call names in `mvp-api`, and nothing else.
pub const Accepted = union(enum(u8)) {
    /// The state already is what the call asks for: nothing was started.
    unchanged: void = 1,
    /// An operation was started, and nothing else is new.
    op: OperationId = 2,
    /// `computers.setup` and `checkpoints.fork`: the new computer.
    computer: ComputerAccepted = 3,
    /// `secrets.add`: the secret as the engine holds it.
    secret: SecretAccepted = 4,
    /// `secrets.attach`: what the computer sees in place of the secret.
    attachment: AttachmentAccepted = 5,
    /// `checkpoints.create`: the checkpoint being made.
    checkpoint: CheckpointAccepted = 6,
    /// `links.approve` of a link with no callback.
    link: LinkAccepted = 7,
    /// `links.approve` of a link with a callback: the port on your Mac that takes it.
    link_callback: LinkCallbackAccepted = 8,
    /// `links.deny`.
    link_denied: LinkId = 9,
    /// `ports.open`.
    port: PortAccepted = 10,
    /// `network.dismiss_ask`: the line set aside.
    ask_dismissed: AskDismiss = 11,
    /// `extensions.remove`: the extension is installed nowhere now, and is no longer kept.
    extension_removed: ExtensionRemove = 12,
    /// `ports.grant`: the range pre-granted.
    ports_granted: PortRange = 13,
    /// `ports.revoke`: the range no longer pre-granted.
    ports_revoked: PortRange = 14,
};

pub const Reply = union(enum(u8)) {
    accepted: Accepted = 1,
    refused: ErrorCode = 2,
};

/// The placeholder a computer sees in place of an attached secret. It names the secret with a
/// fixed 16-hex-digit width so no placeholder is ever a substring of another (`swap.zig`) and is
/// not secret itself.
pub fn placeholder(secret: SecretId) Placeholder {
    var out: Placeholder = .{};
    const written = std.fmt.bufPrint(&out.bytes, "ravine-secret-{x:0>16}", .{@backingInt(secret)}) catch |err| switch (err) {
        // 40 bytes hold the 14-byte prefix and 16 hex digits.
        error.NoSpaceLeft => return out,
    };
    out.len = @intCast(written.len);
    return out;
}

/// The digest of a secret's value that a `secrets.add` request carries into the core in place
/// of the value, so a repeat with another value is told apart. Keyed, so the digest on disk
/// tells nothing about the value without the key, which stays outside the engine's files.
pub fn secretValueDigest(key: *const [32]u8, value: []const u8) [32]u8 {
    var out: [32]u8 = undefined;
    var mac: std.crypto.auth.hmac.sha2.HmacSha256 = .init(key);
    // The state holds the value's last bytes, all of a short one, and the key: wiped once done.
    defer std.crypto.secureZero(u8, std.mem.asBytes(&mac));
    mac.update(value);
    mac.final(&out);
    return out;
}

// ---------------------------------------------------------------------------------------------
// Sealing: what the transport hands the core
// ---------------------------------------------------------------------------------------------

/// `secrets.add` as the core receives it: the value is replaced by its keyed digest.
pub const SealedSecretAdd = struct { name: SecretName, allowed_hosts: SecretHosts, value_digest: [32]u8 };
/// Its `add` has a tag of its own, so a body that was never sealed is refused, never read as
/// one that was.
pub const SealedSecretsMutation = union(enum(u8)) {
    add: SealedSecretAdd = 6,
    attach: Attach = 3,
    detach: Detach = 4,
    delete: SecretRef = 5,
};
/// An install or an enable as the core receives it: the digest shown, and how many parts the
/// engine staged for it just before (`ExtensionPart`), each one thing the manifest brings that
/// the computer lacks. The core takes the change only with exactly those parts staged.
pub const SealedExtensionChange = struct { computer: ComputerId, id: ExtensionId, digest: [32]u8, total: u16 };
/// Its `install` and `enable` have tags of their own, so a body that was never sealed is refused,
/// never read as one that was.
pub const SealedExtensionsMutation = union(enum(u8)) {
    install: SealedExtensionChange = 6,
    disable: ExtensionOnComputer = 2,
    enable: SealedExtensionChange = 7,
    remove: ExtensionRemove = 4,
};
/// A mutating call as the core receives it: the same as `MutationCall`, but a secret's value
/// never in it, and an extension's change with the count of its staged parts.
pub const SealedCall = union(enum(u8)) {
    computers: ComputersMutation = 2,
    network: NetworkMutation = 3,
    secrets: SealedSecretsMutation = 4,
    checkpoints: CheckpointsMutation = 5,
    links: LinksMutation = 6,
    ports: PortsMutation = 7,
    extensions: SealedExtensionsMutation = 10,
};
pub const SealedRequest = struct { history: HistoryId, call: SealedCall };

pub const SealError = FrameError || DecodeError || EncodeError;

/// What the transport holds after sealing a request: the sealed body for the core, and the
/// secret's value, when the call carries one, for the secret store and nothing else.
pub const Sealed = struct {
    body: []u8,
    secret_value: ?[]const u8,
};

comptime {
    const req_fields = @typeInfo(SealedRequest).@"struct".field_names;
    if (req_fields.len != 2 or !std.mem.eql(u8, req_fields[0], "history") or !std.mem.eql(u8, req_fields[1], "call")) {
        @compileError("SealedRequest layout mismatch");
    }
    const add_fields = @typeInfo(SealedSecretAdd).@"struct".field_names;
    if (add_fields.len != 3 or !std.mem.eql(u8, add_fields[0], "name") or !std.mem.eql(u8, add_fields[1], "allowed_hosts") or !std.mem.eql(u8, add_fields[2], "value_digest")) {
        @compileError("SealedSecretAdd layout mismatch");
    }
    for (.{ "computers", "network", "checkpoints", "links", "ports" }) |g| {
        if (@backingInt(@field(std.meta.Tag(MutationCall), g)) != @backingInt(@field(std.meta.Tag(SealedCall), g))) @compileError("tag mismatch: " ++ g);
        if (@FieldType(MutationCall, g) != @FieldType(SealedCall, g)) @compileError("type mismatch: " ++ g);
    }
    for (.{ "attach", "detach", "delete" }) |a| {
        if (@backingInt(@field(std.meta.Tag(SecretsMutation), a)) != @backingInt(@field(std.meta.Tag(SealedSecretsMutation), a))) @compileError("secret tag mismatch: " ++ a);
        if (@FieldType(SecretsMutation, a) != @FieldType(SealedSecretsMutation, a)) @compileError("secret type mismatch: " ++ a);
    }
    for (.{ "disable", "remove" }) |a| {
        if (@backingInt(@field(std.meta.Tag(ExtensionsMutation), a)) != @backingInt(@field(std.meta.Tag(SealedExtensionsMutation), a))) @compileError("ext tag mismatch: " ++ a);
        if (@FieldType(ExtensionsMutation, a) != @FieldType(SealedExtensionsMutation, a)) @compileError("ext type mismatch: " ++ a);
    }
}

/// Turns a request as it arrived into the body the core reads. The frame is checked; for
/// `secrets.add` the value is replaced by `secretValueDigest(key, value)`, and handed back apart
/// in `Sealed.secret_value`, pointing into `body_in`. This runs in the transport, outside the
/// core, so a secret's value never enters the core's code. An extension's install or enable
/// carries `staged`, the number of parts the engine staged for it.
pub fn seal(key: *const [32]u8, header: Header, body_in: []const u8, out: []u8, scratch: *Request, staged: u16) SealError!Sealed {
    // Always wipe the decoded copy of any secret value, including on decode or encode errors.
    defer std.crypto.secureZero(u8, std.mem.asBytes(scratch));
    try checkFrame(header, body_in);
    try decodeAll(Request, body_in, scratch);
    var value: ?[]const u8 = null;
    var w: BufferWriter = .{ .buf = out };
    try encode(&w, HistoryId, &scratch.history);
    const SCTag = std.meta.Tag(SealedCall);
    const SSMTag = std.meta.Tag(SealedSecretsMutation);
    const SEMTag = std.meta.Tag(SealedExtensionsMutation);
    switch (tagOf(MutationCall, &scratch.call)) {
        .computers, .network, .checkpoints, .links, .ports => try encode(&w, MutationCall, &scratch.call),
        .secrets => {
            try writeInt(&w, u8, @backingInt(SCTag.secrets));
            const s = constCaseOf(MutationCall, "secrets", &scratch.call);
            switch (tagOf(SecretsMutation, s)) {
                .add => {
                    const a = constCaseOf(SecretsMutation, "add", s);
                    // The value is the last field of the request, so its bytes end the body.
                    value = body_in[body_in.len - a.value.len ..];
                    const value_digest = secretValueDigest(key, a.value.slice());
                    try writeInt(&w, u8, @backingInt(SSMTag.add));
                    try encode(&w, SecretName, &a.name);
                    try encode(&w, SecretHosts, &a.allowed_hosts);
                    try encode(&w, [32]u8, &value_digest);
                },
                .attach, .detach, .delete => try encode(&w, SecretsMutation, s),
            }
        },
        .extensions => {
            try writeInt(&w, u8, @backingInt(SCTag.extensions));
            const e = constCaseOf(MutationCall, "extensions", &scratch.call);
            switch (tagOf(ExtensionsMutation, e)) {
                .install => {
                    const i = constCaseOf(ExtensionsMutation, "install", e);
                    const sealed_ext: SealedExtensionChange = .{ .computer = i.computer, .id = i.id, .digest = i.shown_digest, .total = staged };
                    try writeInt(&w, u8, @backingInt(SEMTag.install));
                    try encode(&w, SealedExtensionChange, &sealed_ext);
                },
                .enable => {
                    const i = constCaseOf(ExtensionsMutation, "enable", e);
                    const sealed_ext: SealedExtensionChange = .{ .computer = i.computer, .id = i.id, .digest = i.shown_digest, .total = staged };
                    try writeInt(&w, u8, @backingInt(SEMTag.enable));
                    try encode(&w, SealedExtensionChange, &sealed_ext);
                },
                .disable, .remove => try encode(&w, ExtensionsMutation, e),
            }
        },
    }
    return .{ .body = w.written(), .secret_value = value };
}

pub const CallRefused = struct { session: SessionId, number: u64, code: ErrorCode };
/// A new computer starts with no allowed host.
pub const ComputerAdded = struct {
    computer: ComputerId,
    name: ComputerName,
    state: ComputerState,
    network_mode: NetworkMode,
    parent_computer: ?ComputerId,
    parent_checkpoint: ?CheckpointId,
    op: ?OperationId,
};
/// `pause_cause` is the row's from this event on: null for a state it is not kept in.
pub const ComputerStateChanged = struct { computer: ComputerId, state: ComputerState, pause_cause: ?PauseCause = null };
/// A computer is now at `checkpoint`: one just taken of it (`taken`), or one it went back to.
/// `parent` is the checkpoint it was at before, null when it was at none: of a checkpoint just
/// taken, the checkpoint it descends from. `label` is the text a checkpoint just taken was asked
/// for with; one gone back to has none here, as it had its own when it was taken.
pub const ComputerCheckpoint = struct {
    computer: ComputerId,
    checkpoint: CheckpointId,
    parent: ?CheckpointId,
    taken: bool,
    label: ?Label,
    trigger: ?CheckpointTrigger = null,
};
pub const SecretAdded = struct { secret: SecretId, name: SecretName };
pub const SecretHost = struct { secret: SecretId, host: Host };
// An event about a computer names it, even when its row is named another way: the record files
// the event under its computer from the event alone, though the events that first told of the
// row may have left the ring.
pub const LinkResolved = struct { link: LinkId, outcome: LinkOutcome, computer: ComputerId };
pub const PortStateChanged = struct { port: PortId, state: PortState, computer: ComputerId };
pub const PortClosed = struct { port: PortId, computer: ComputerId };
/// A computer's helper generation or policy numbers changed.
pub const ComputerEpochs = struct { computer: ComputerId, helper_gen: u32, policy_epoch: u64, acked_epoch: u64 };
/// A service granted to a computer, with its grant's id: in the computer's row now.
pub const ServiceGranted = struct { computer: ComputerId, grant: ServiceGrant };
pub const OperationStarted = struct {
    op: OperationId,
    computer: ?ComputerId,
    kind: OperationKind,
    /// Whether the operation holds its computer until it finishes.
    holds_computer: bool,
};
/// `computer` is the computer the operation was about, as `operation_started` told.
pub const OperationFinished = struct { op: OperationId, outcome: OperationOutcome, computer: ?ComputerId };
/// What an import sent from your Mac and what it left there, counted by the walk of the source:
/// facts of the Mac. Carried on every end of an import whose walk ran: done, failed, or not known.
pub const ImportSummary = struct {
    files: u32,
    dirs: u32,
    links: u32,
    bytes: u64,
    skipped_ignored: u32,
    skipped_env: u32,
    /// Links whose target is outside what was copied: their text never leaves your Mac.
    skipped_links_outside: u32,
    /// Pipes, sockets, devices, and folders on another disk.
    skipped_special: u32,
    skipped_unreadable: u32,
    /// Git repositories sent: `.git` folders, each with its whole history. A `.git` file of a
    /// worktree or submodule is not counted: its history stays where it points.
    repositories: u16,
    /// Git remotes that use SSH, in the repositories copied.
    ssh_remotes: u16,
    /// Of those, the ones rewritten to HTTPS in the copy.
    remotes_rewritten: u16,
    /// Credentials taken out of the Git configs copied: a user and password in a remote's URL,
    /// `http.*.extraheader` and `credential.*` entries.
    credentials_removed: u16,
    /// How many times the Mac started to send this import into the computer: more than one when
    /// a try was cut, by a crash or a lost session, and the import sent again.
    attempts: u8,
};
/// The record's line of one import: a fact written by the engine, outside the computer.
pub const FilesImported = struct {
    computer: ComputerId,
    op: OperationId,
    spec: ImportSpec,
    outcome: OperationOutcome,
    /// What your Mac sent and left behind; null when no walk ran.
    summary: ?ImportSummary,
};

/// What happened. Every change of the state the clients see puts out one of these.
pub const Event = union(enum(u8)) {
    session_registered: SessionRef = 1,
    session_evicted: SessionRef = 2,
    call_refused: CallRefused = 3,
    computer_added: ComputerAdded = 4,
    computer_state: ComputerStateChanged = 5,
    computer_dropped: ComputerRef = 6,
    computer_checkpoint: ComputerCheckpoint = 7,
    network_mode: SetMode = 8,
    host_allowed: HostChange = 9,
    host_revoked: HostChange = 10,
    secret_added: SecretAdded = 11,
    secret_host: SecretHost = 12,
    secret_attached: Attach = 13,
    secret_detached: Detach = 14,
    secret_deleted: SecretRef = 15,
    link_requested: LinkRow = 16,
    link_resolved: LinkResolved = 17,
    port_opening: PortRow = 18,
    port_state: PortStateChanged = 19,
    port_closed: PortClosed = 20,
    operation_started: OperationStarted = 21,
    operation_finished: OperationFinished = 22,
    computer_epochs: ComputerEpochs = 23,
    host_read: HostChange = 24,
    host_unread: HostChange = 25,
    rule_added: RuleRow = 26,
    rule_removed: RuleRef = 27,
    ask_unlisted: AskUnlisted = 28,
    /// A line of a computer's ask raised or changed, whole.
    ask_line: AskLineRow = 29,
    ask_line_closed: AskLineRef = 30,
    /// An extension's row on a computer added or changed, whole: installed, disabled or enabled.
    extension_row: ExtensionRow = 31,
    /// An extension's row on a computer removed: the extension was removed.
    extension_row_removed: ExtensionRowRef = 32,
    /// An import ended: what was copied, or why nothing was.
    files_imported: FilesImported = 33,
    service_granted: ServiceGranted = 34,
    service_revoked: ServiceRef = 35,
    /// A computer's listeners, whole: reported, passed over, or cleared.
    listeners_changed: ListenerSet = 36,
    port_granted: PortRange = 37,
    port_revoked: PortRange = 38,
};

/// An event with its number. `ends_input` marks the last event of one input: a client applies
/// events only up to such a mark, so it never holds a state between two events of one input.
pub const EventRecord = struct {
    seq: EventSeq,
    ends_input: bool,
    event: Event,
};

pub const events_per_message_max = 40;

// ---------------------------------------------------------------------------------------------
// Replies to reads
// ---------------------------------------------------------------------------------------------

pub const RecorderState = enum(u8) { running = 1, behind = 2, stopped = 3 };
pub const EngineStatus = struct {
    version: u16,
    history: HistoryId,
    event_seq: EventSeq,
    recorder_acked_seq: EventSeq,
    recorder_state: RecorderState,
    computers_count: u16,
};

/// A computer without its hosts, which `network.list_hosts` gives.
pub const ComputerSummary = struct {
    id: ComputerId,
    name: ComputerName,
    state: ComputerState,
    network_mode: NetworkMode,
    ssh_alias: SshAlias,
    last_checkpoint: ?CheckpointId,
    parent_computer: ?ComputerId,
    parent_checkpoint: ?CheckpointId,
    op: ?OperationId,
    /// The ports of your Mac the computer is granted, each with its label and grant id, as its
    /// row holds them.
    services: List(ServiceGrant, services_max) = .{},
    /// Why the computer is paused, when nobody asked for it: kept while an operation that may leave
    /// it paused holds it, and null once it runs again or stopped.
    pause_cause: ?PauseCause = null,
};
pub const ComputerList = struct { rows: List(ComputerSummary, 32) };
pub const SshInfo = struct {
    ssh_alias: SshAlias,
    user: SshUser,
    config_installed: bool,
    ssh_command: SshCommand,
};
pub const HostLists = struct {
    allowed: List(Host, 64),
    read: List(Host, 64),
    seen: List(Host, 64),
    denied: List(Host, 64),
    /// The ports of your Mac the computer is granted, each on its own channel: the port, the
    /// label you gave it and the grant's id.
    services: List(ServiceGrant, services_max) = .{},
    /// `seen` and `denied` hold the hosts the record names last. At least this many more are in the
    /// record alone, of each.
    seen_left_out: u32 = 0,
    denied_left_out: u32 = 0,
};
pub const SecretSummary = struct {
    id: SecretId,
    name: SecretName,
    allowed_hosts: SecretHosts,
    attached_computers: List(ComputerId, 32),
    /// The engine no longer has the secret's value, as after a move to another Mac: until it is deleted,
    /// or its value is there again, nothing that might show a value is handed out, of any computer.
    value_missing: bool = false,
};
/// A page of rows; `next` is what to pass as `after` for the next page, when there is one.
pub const SecretList = struct { rows: List(SecretSummary, 16), next: ?SecretId };
pub const CheckpointTrigger = enum(u8) { asked = 1, scheduled = 2, before_restore = 3, before_drop = 4 };
pub const CheckpointRow = struct {
    id: CheckpointId,
    created_at_ns: i64,
    trigger: CheckpointTrigger,
    label: ?Label,
    parent: ?CheckpointId,
};
pub const CheckpointList = struct { rows: List(CheckpointRow, 256), next: ?CheckpointId };
pub const DiffKind = enum(u8) { added = 1, removed = 2, changed = 3 };
pub const DiffRow = struct { path: Path, kind: DiffKind, size_before: ?u64, size_after: ?u64 };
pub const DiffList = struct { rows: List(DiffRow, 48), next: ?u32 };
pub const LinkList = struct { rows: List(LinkRow, 32), next: ?LinkId };
/// The ports, the listeners and the pre-grants of every computer, or of one.
pub const PortList = struct { rows: List(PortRow, 128), listeners: List(ListenerRow, 1024), grants: List(PortRange, 256) };
/// The most rules one computer holds: every shipped model extension's together (Anthropic,
/// OpenAI, Google and Local Model bring 39) with room for rules of your own. Every row at its
/// longest still fits `network.list_rules` in one frame.
pub const rules_per_computer = 64;
pub const RuleList = struct { ask_unlisted: bool, rows: List(Rule, rules_per_computer) };
/// Every open line of every computer, each at its longest, in one frame (`core/limits.zig`).
pub const ask_lines_max = 160;
pub const AskList = struct { revision: u64, rows: List(AskLineRow, ask_lines_max) };
pub const RecordHead = struct { seq: u64, hash: [32]u8, time_ns: i64 };
pub const RecordVerify = struct { ok: bool, checked_lines: u64, first_bad_seq: ?u64 };
/// A page of record lines, as JSONL text with `"v":1` on each line.
pub const RecordLines = struct { lines: RecordText, next_seq: ?u64 };
pub const ReceiptSummary = struct {
    id: ReceiptId,
    computer: ComputerId,
    from: ?CheckpointId,
    to: ?CheckpointId,
    started_ns: i64,
    ended_ns: i64,
    title: ReceiptTitle,
};
pub const ReceiptList = struct { rows: List(ReceiptSummary, 128), next: ?ReceiptId };
pub const FactKind = enum(u8) { model_call = 1, tool_call = 2, file_change = 3, host_reached = 4, gap = 5 };
pub const Fact = struct { kind: FactKind, text: FactText };
/// A receipt: the facts Ravine saw, oldest first, as many as `facts` holds.
pub const Receipt = struct {
    summary: ReceiptSummary,
    facts: List(Fact, 64),
    /// How many facts of the receipt come after those `facts` holds, at most `maxInt(u32)`: an
    /// export holds them all.
    omitted_facts: u32 = 0,
};
pub const Chunk = struct { index: u16, count: u16, bytes: ChunkBytes };
pub const ExportResult = union(enum(u8)) { text: Chunk = 1, written: Path = 2 };

/// The answer to each read, named by its group and action; but for `diff_gaps`, asked as
/// `checkpoints.diff` and answered as `receipts.get`.
pub const ReadReply = union(enum(u8)) {
    engine_status: EngineStatus = 1,
    computers_list: ComputerList = 2,
    computers_get: ComputerSummary = 3,
    computers_ssh_info: SshInfo = 4,
    network_list_hosts: HostLists = 5,
    secrets_list: SecretList = 6,
    checkpoints_list: CheckpointList = 7,
    checkpoints_diff: DiffList = 8,
    links_list_pending: LinkList = 9,
    ports_list: PortList = 10,
    record_query: RecordLines = 11,
    record_head: RecordHead = 12,
    record_verify: RecordVerify = 13,
    receipts_list: ReceiptList = 14,
    receipts_get: Receipt = 15,
    receipts_export: ExportResult = 16,
    refused: ErrorCode = 17,
    record_opinions: RecordLines = 18,
    network_list_rules: RuleList = 19,
    network_list_asks: AskList = 20,
    /// `extensions.list` and `extensions.inspect`: JSON text, in parts, each a reply, as an
    /// export's text is.
    extensions_list: Chunk = 21,
    extensions_inspect: Chunk = 22,
    extensions_import: ImportReply = 25,
    /// The panels, as JSON text, in parts (`loop/panels_read.zig`).
    panels_list: Chunk = 23,
    /// What a panel shows of a computer's record, as the evaluator writes it, in parts.
    panels_show: Chunk = 24,
    ports_preview_key: PreviewKey = 26,
    record_browse: RecordBrowseLines = 27,
};

/// An extension imported: its id, and the digest of its manifest, which installing it shows.
pub const ExtensionImported = struct { id: ExtensionId, digest: [32]u8 };
/// An import refused: `code` names why, and for `manifest_refused`, `reason` and `field` name
/// what was wrong with the manifest and where (`extensions.manifest.writeRefusal`).
pub const ImportRefusal = struct { code: ErrorCode, reason: ManifestReason, field: ManifestField };
pub const ImportReply = union(enum(u8)) { imported: ExtensionImported = 1, refused: ImportRefusal = 2 };

/// Asks the engine process to stop cleanly (`quitting-the-mac-app`).
/// When `force` is false, the engine refuses unless every computer is stopped and no operation is
/// under way. When `app_managed_only` is true, the engine also refuses unless it was started with
/// `--managed-by-app`.
pub const EngineStop = struct {
    history: HistoryId,
    force: bool = false,
    app_managed_only: bool = false,
};

pub const EngineStopReply = union(enum(u8)) {
    stopping: void = 1,
    refused: ErrorCode = 2,
};

/// The body of a `reply`: the reply to a mutating call, the answer to a read, or the reply to
/// `stop_engine`.
pub const ReplyBody = union(enum(u8)) { call: Reply = 1, read: ReadReply = 2, stop_engine: EngineStopReply = 3 };

pub const Hello = struct { versions: List(u16, 8), role: ClientRole };
/// `nonce`: what every later message of the connection echoes in its header. The engine takes
/// a message only with it, from the peer whose audit token it read before sending it.
pub const Welcome = struct { version: u16, history: HistoryId, last_event: EventSeq, nonce: [nonce_size]u8 };
pub const Registered = struct { session: SessionId };
pub const Events = struct { history: HistoryId, records: List(EventRecord, events_per_message_max) };
pub const Resync = struct { history: HistoryId, last_event: EventSeq };
pub const StateChunk = struct {
    history: HistoryId,
    event_seq: EventSeq,
    index: u16,
    count: u16,
    bytes: ChunkBytes,
};
pub const ErrorMsg = struct { code: ErrorCode };

/// The body type of each kind of message.
pub fn Body(comptime kind: Kind) type {
    return switch (kind) {
        .hello => Hello,
        .welcome => Welcome,
        .register => void,
        .registered => Registered,
        .request => Request,
        .read => Read,
        .reply => ReplyBody,
        .state => StateChunk,
        .follow => Follow,
        .events => Events,
        .resync => Resync,
        .error_msg => ErrorMsg,
        .stop_engine => EngineStop,
    };
}

// ---------------------------------------------------------------------------------------------
// The codec
// ---------------------------------------------------------------------------------------------

pub const EncodeError = error{NoSpace};
pub const DecodeError = error{ Truncated, TrailingBytes, InvalidTag, TooLong, InvalidBool };

/// Writes into a fixed buffer.
pub const BufferWriter = struct {
    buf: []u8,
    pos: usize = 0,

    pub fn writeAll(self: *BufferWriter, bytes: []const u8) EncodeError!void {
        if (bytes.len > self.buf.len - self.pos) return error.NoSpace;
        @memcpy(self.buf[self.pos..][0..bytes.len], bytes);
        self.pos += bytes.len;
    }

    pub fn written(self: *const BufferWriter) []u8 {
        return self.buf[0..self.pos];
    }
};

/// Hashes what is written, for a digest of an encoding without holding it.
pub const HashWriter = struct {
    hasher: std.crypto.hash.sha2.Sha256 = .init(.{}),

    pub fn writeAll(self: *HashWriter, bytes: []const u8) EncodeError!void {
        self.hasher.update(bytes);
    }

    pub fn final(self: *HashWriter) [32]u8 {
        return self.hasher.finalResult();
    }
};

pub const Reader = struct {
    bytes: []const u8,
    pos: usize = 0,

    pub fn take(self: *Reader, n: usize) DecodeError![]const u8 {
        if (n > self.bytes.len - self.pos) return error.Truncated;
        const out = self.bytes[self.pos..][0..n];
        self.pos += n;
        return out;
    }

    pub fn int(self: *Reader, comptime T: type) DecodeError!T {
        const b = try self.take(@sizeOf(T));
        return std.mem.readInt(T, b[0..@sizeOf(T)], .little);
    }

    /// Refuses bytes left after the value.
    pub fn finish(self: *const Reader) DecodeError!void {
        if (self.pos != self.bytes.len) return error.TrailingBytes;
    }
};

fn writeInt(w: anytype, comptime T: type, value: T) EncodeError!void {
    var b: [@sizeOf(T)]u8 = undefined;
    std.mem.writeInt(T, &b, value, .little);
    try w.writeAll(&b);
}

pub fn encode(w: anytype, comptime T: type, value: *const T) EncodeError!void {
    switch (@typeInfo(T)) {
        .void => {},
        .bool => try writeInt(w, u8, @intFromBool(value.*)),
        .int => try writeInt(w, T, value.*),
        .@"enum" => |e| try writeInt(w, e.tag_type, @backingInt(value.*)),
        .optional => |o| if (value.*) |*inner| {
            try writeInt(w, u8, 1);
            try encode(w, o.child, inner);
        } else {
            try writeInt(w, u8, 0);
        },
        .array => |a| if (a.child == u8) {
            try w.writeAll(value);
        } else {
            for (value) |*item| try encode(w, a.child, item);
        },
        .@"struct" => |s| if (@hasDecl(T, "encodeWire")) {
            try value.encodeWire(w);
        } else {
            inline for (s.field_names, s.field_types) |name, F| try encode(w, F, &@field(value.*, name));
        },
        .@"union" => |u| {
            const Tag = u.tag_type.?;
            const tag = tagOf(T, value);
            try writeInt(w, @typeInfo(Tag).@"enum".tag_type, @backingInt(tag));
            inline for (u.field_names, u.field_types) |name, F| {
                if (tag == @field(Tag, name)) {
                    try encode(w, F, constCaseOf(T, name, value));
                    return;
                }
            }
        },
        .type, .noreturn, .float, .pointer, .comptime_float, .comptime_int, .undefined, .null => unsupported(T),
        .error_union, .error_set, .@"fn", .@"opaque", .frame, .@"anyframe", .vector => unsupported(T),
        .enum_literal, .spirv => unsupported(T),
    }
}

pub fn decodeInto(comptime T: type, r: *Reader, out: *T) DecodeError!void {
    switch (@typeInfo(T)) {
        .void => {},
        .bool => out.* = switch (try r.int(u8)) {
            0 => false,
            1 => true,
            2...255 => return error.InvalidBool,
        },
        .int => out.* = try r.int(T),
        .@"enum" => |e| out.* = std.enums.fromInt(T, try r.int(e.tag_type)) orelse return error.InvalidTag,
        .optional => |o| switch (try r.int(u8)) {
            0 => out.* = null,
            1 => {
                // Decoded in place, never through a copy: a copy would take its size of the
                // caller's stack, and could leave a secret's value behind on it.
                out.* = @as(o.child, undefined);
                // Part of a value that failed to decode can be part of a secret's value.
                errdefer std.crypto.secureZero(u8, std.mem.asBytes(out));
                try decodeInto(o.child, r, someOf(T, out));
            },
            2...255 => return error.InvalidTag,
        },
        .array => |a| if (a.child == u8) {
            @memcpy(out, try r.take(a.len));
        } else {
            for (out) |*item| try decodeInto(a.child, r, item);
        },
        .@"struct" => |s| if (@hasDecl(T, "decodeWire")) {
            try T.decodeWire(out, r);
        } else {
            inline for (s.field_names, s.field_types) |name, F| try decodeInto(F, r, &@field(out.*, name));
        },
        .@"union" => |u| {
            const Tag = u.tag_type.?;
            const tag = std.enums.fromInt(Tag, try r.int(@typeInfo(Tag).@"enum".tag_type)) orelse
                return error.InvalidTag;
            // Part of a value that failed to decode can be part of a secret's value.
            errdefer std.crypto.secureZero(u8, std.mem.asBytes(out));
            try decodeUnionPayload(T, tag, r, out);
        },
        .type, .noreturn, .float, .pointer, .comptime_float, .comptime_int, .undefined, .null => unsupported(T),
        .error_union, .error_set, .@"fn", .@"opaque", .frame, .@"anyframe", .vector => unsupported(T),
        .enum_literal, .spirv => unsupported(T),
    }
}

// A debug build reads a union's case, or takes a pointer to its payload or to an optional's
// value, by loading the whole union or optional onto the stack: up to a frame's body of it.
// Done in a function of its own, never inlined, that copy is gone once the function returns,
// so copies never add up along a chain of calls or across the cases of one function, and a
// call fits the stack of a thread an app starts (512 KiB on macOS).

fn usesSmallCase(comptime T: type, comptime F: type) bool {
    return @sizeOf(F) <= small_case_max and !mayHold(T, SecretValue) and !mayHold(T, PreviewKeyText);
}

/// Decodes the payload of tagged union `T` for an already-read `tag`, writing in place.
pub fn decodeUnionPayload(comptime T: type, tag: std.meta.Tag(T), r: *Reader, out: *T) DecodeError!void {
    const u = @typeInfo(T).@"union";
    const Tag = u.tag_type.?;
    inline for (u.field_names, u.field_types) |name, F| {
        if (tag == @field(Tag, name)) {
            if (comptime usesSmallCase(T, F)) return decodeSmallCase(T, name, r, out);
            // Decoded in place, never through a copy: a copy of each case would take
            // its size of the caller's stack, all of them at once in a debug build.
            out.* = @unionInit(T, name, undefined);
            try decodeInto(F, r, caseOf(T, name, out));
            return;
        }
    }
}

/// The largest payload of a union decoded through a copy of its own.
const small_case_max = 256;

/// Decodes the case `name` of `T` through a copy of its small payload. Taking the case in place
/// first writes the whole union, which for an `Event` is a link's URL in length, whatever the case.
/// A union that may hold a secret's value is never decoded here: the whole write covers the value
/// `out` held before.
noinline fn decodeSmallCase(comptime T: type, comptime name: []const u8, r: *Reader, out: *T) DecodeError!void {
    var payload: @FieldType(T, name) = undefined;
    try decodeInto(@FieldType(T, name), r, &payload);
    out.* = @unionInit(T, name, payload);
}

/// Whether `T` holds a `Needle` anywhere in its fields. A pointer may point at one.
pub fn mayHold(comptime T: type, comptime Needle: type) bool {
    @setEvalBranchQuota(1_000_000);
    if (T == Needle) return true;
    return switch (@typeInfo(T)) {
        .@"struct" => |s| for (s.field_types) |F| {
            if (mayHold(F, Needle)) break true;
        } else false,
        .@"union" => |u| for (u.field_types) |F| {
            if (mayHold(F, Needle)) break true;
        } else false,
        .optional => |o| mayHold(o.child, Needle),
        .array => |a| mayHold(a.child, Needle),
        .void, .bool, .int, .@"enum" => false,
        .type, .noreturn, .float, .pointer, .comptime_float, .comptime_int, .undefined, .null => true,
        .error_union, .error_set, .@"fn", .@"opaque", .frame, .@"anyframe", .vector => true,
        .enum_literal, .spirv => true,
    };
}

/// The case `u` holds. Uses `@as` directly rather than `std.meta.activeTag(u.*)` so a debug
/// build on x86_64 does not pass `u.*` by value across a second call frame (tripling the stack
/// footprint of a large union like `ReplyBody`).
pub noinline fn tagOf(comptime T: type, u: *const T) std.meta.Tag(T) {
    return @as(std.meta.Tag(T), u.*);
}

/// The payload of the case `name` of `u`, which holds that case.
pub noinline fn caseOf(comptime T: type, comptime name: []const u8, u: *T) *@FieldType(T, name) {
    return &@field(u.*, name);
}

/// The payload of the case `name` of `u`, which holds that case.
pub noinline fn constCaseOf(comptime T: type, comptime name: []const u8, u: *const T) *const @FieldType(T, name) {
    return &@field(u.*, name);
}

/// The value `opt` holds; it holds one.
noinline fn someOf(comptime T: type, opt: *T) *@typeInfo(T).optional.child {
    return &opt.*.?;
}

/// Decodes a whole buffer as one `T`, refusing trailing bytes. On a refusal `out` is wiped: what
/// was decoded of it can hold a secret's value.
pub fn decodeAll(comptime T: type, bytes: []const u8, out: *T) DecodeError!void {
    errdefer std.crypto.secureZero(u8, std.mem.asBytes(out));
    var r: Reader = .{ .bytes = bytes };
    try decodeInto(T, &r, out);
    try r.finish();
}

/// Encodes `value` into `buf` and returns the bytes written.
pub fn encodeToBuffer(comptime T: type, value: *const T, buf: []u8) EncodeError![]u8 {
    var w: BufferWriter = .{ .buf = buf };
    try encode(&w, T, value);
    return w.written();
}

// ---------------------------------------------------------------------------------------------
// Protocol v9 compatibility codecs (shared by wire v9 negotiation and saved state v12 migration),
// and by v8's: what version 10 added, neither has
// ---------------------------------------------------------------------------------------------

/// The field version 10 added to the rows that hold a computer's state and to its event.
const v10_field = "pause_cause";

/// Encodes a value of a type that has a `pause_cause` in protocol v9 / state v12 layout: without it.
pub fn encodeUncaused(w: anytype, comptime T: type, value: *const T) EncodeError!void {
    comptime std.debug.assert(@hasField(T, v10_field));
    inline for (@typeInfo(T).@"struct".field_names, @typeInfo(T).@"struct".field_types) |name, F| {
        if (comptime !std.mem.eql(u8, name, v10_field)) try encode(w, F, &@field(value, name));
    }
}

/// Decodes a value of protocol v9 / state v12 layout. Why a computer is paused is not known.
pub fn decodeUncaused(comptime T: type, r: *Reader, out: *T) DecodeError!void {
    comptime std.debug.assert(@hasField(T, v10_field));
    inline for (@typeInfo(T).@"struct".field_names, @typeInfo(T).@"struct".field_types) |name, F| {
        if (comptime !std.mem.eql(u8, name, v10_field)) try decodeInto(F, r, &@field(out, name));
    }
    @field(out, v10_field) = null;
}

/// Encodes a list of such values.
pub fn encodeListUncaused(w: anytype, list: anytype) EncodeError!void {
    try writeInt(w, u16, list.len);
    for (list.constSlice()) |*item| try encodeUncaused(w, @TypeOf(list.*).Item, item);
}

pub fn decodeListUncaused(r: *Reader, out: anytype) DecodeError!void {
    const List_ = @TypeOf(out.*);
    const count = try r.int(u16);
    if (count > List_.capacity) return error.TooLong;
    out.len = count;
    for (out.items[0..count]) |*item| try decodeUncaused(List_.Item, r, item);
}

/// Whether version 10 added field `name` to `HostLists`.
fn hostListsSinceV10(comptime name: []const u8) bool {
    return std.mem.eql(u8, name, "seen_left_out") or std.mem.eql(u8, name, "denied_left_out");
}

/// Encodes `lists` in the layout of protocols 8 and 9, which do not say how many hosts are left out.
fn encodeHostListsV9(w: anytype, lists: *const HostLists) EncodeError!void {
    inline for (@typeInfo(HostLists).@"struct".field_names, @typeInfo(HostLists).@"struct".field_types) |name, F| {
        if (comptime !hostListsSinceV10(name)) try encode(w, F, &@field(lists, name));
    }
}

fn decodeHostListsV9(r: *Reader, out: *HostLists) DecodeError!void {
    inline for (@typeInfo(HostLists).@"struct".field_names, @typeInfo(HostLists).@"struct".field_types) |name, F| {
        if (comptime hostListsSinceV10(name)) @field(out, name) = 0 else try decodeInto(F, r, &@field(out, name));
    }
}

const secret_v10_field = "value_missing";

/// Encodes `list` in the layout of protocols 8 and 9, which do not say that a value is missing.
fn encodeSecretListV9(w: anytype, list: *const SecretList) EncodeError!void {
    try writeInt(w, u16, list.rows.len);
    for (list.rows.constSlice()) |*row| {
        inline for (@typeInfo(SecretSummary).@"struct".field_names, @typeInfo(SecretSummary).@"struct".field_types) |name, F| {
            if (comptime !std.mem.eql(u8, name, secret_v10_field)) try encode(w, F, &@field(row, name));
        }
    }
    try encode(w, ?SecretId, &list.next);
}

fn decodeSecretListV9(r: *Reader, out: *SecretList) DecodeError!void {
    const count = try r.int(u16);
    if (count > @TypeOf(out.rows).capacity) return error.TooLong;
    out.rows.len = count;
    for (out.rows.items[0..count]) |*row| {
        inline for (@typeInfo(SecretSummary).@"struct".field_names, @typeInfo(SecretSummary).@"struct".field_types) |name, F| {
            if (comptime std.mem.eql(u8, name, secret_v10_field)) @field(row, name) = false else try decodeInto(F, r, &@field(row, name));
        }
    }
    try decodeInto(?SecretId, r, &out.next);
}

/// The state `ev` says a computer is in now; null of any other event.
pub fn stateTold(ev: *const Event) ?*const ComputerStateChanged {
    return switch (eventV8Kind(tagOf(Event, ev))) {
        .computer_state => constCaseOf(Event, "computer_state", ev),
        .port_opening, .v9_only, .call_refused, .operation_finished, .files_imported, .common => null,
    };
}

/// Encodes `ev` in protocol v9 / state v12 layout. Every event of today's is one of v9's.
pub fn encodeEventV9(w: anytype, ev: *const Event) EncodeError!void {
    switch (eventV8Kind(tagOf(Event, ev))) {
        .computer_state => {
            try writeInt(w, u8, @backingInt(std.meta.Tag(Event).computer_state));
            try encodeUncaused(w, ComputerStateChanged, constCaseOf(Event, "computer_state", ev));
        },
        .port_opening, .v9_only, .call_refused, .operation_finished, .files_imported, .common => try encode(w, Event, ev),
    }
}

/// Decodes a protocol v9 / state v12 `Event`.
pub fn decodeEventV9(r: *Reader, out: *Event) DecodeError!void {
    const tag = std.enums.fromInt(std.meta.Tag(Event), try r.int(u8)) orelse return error.InvalidTag;
    errdefer std.crypto.secureZero(u8, std.mem.asBytes(out));
    switch (eventV8Kind(tag)) {
        .computer_state => {
            out.* = .{ .computer_state = undefined };
            try decodeUncaused(ComputerStateChanged, r, caseOf(Event, "computer_state", out));
        },
        .port_opening, .v9_only, .call_refused, .operation_finished, .files_imported, .common => try decodeUnionPayload(Event, tag, r, out),
    }
}

pub fn encodeEventRecordV9(w: anytype, rec: *const EventRecord) EncodeError!void {
    try encode(w, EventSeq, &rec.seq);
    try encode(w, bool, &rec.ends_input);
    try encodeEventV9(w, &rec.event);
}

pub fn decodeEventRecordV9(r: *Reader, out: *EventRecord) DecodeError!void {
    try decodeInto(EventSeq, r, &out.seq);
    try decodeInto(bool, r, &out.ends_input);
    try decodeEventV9(r, &out.event);
}

pub fn encodeEventsV9(events: *const Events, buf: []u8) EncodeError![]u8 {
    return encodeEventsOlder(events, buf, encodeEventRecordV9);
}

pub noinline fn decodeEventsV9(bytes: []const u8, out: *Events) DecodeError!void {
    return decodeEventsOlder(bytes, out, decodeEventRecordV9);
}

fn encodeEventsOlder(events: *const Events, buf: []u8, comptime encodeRecord: anytype) EncodeError![]u8 {
    var w: BufferWriter = .{ .buf = buf };
    try encode(&w, HistoryId, &events.history);
    try writeInt(&w, u16, events.records.len);
    for (events.records.constSlice()) |*rec| try encodeRecord(&w, rec);
    return w.written();
}

fn decodeEventsOlder(bytes: []const u8, out: *Events, comptime decodeRecord: anytype) DecodeError!void {
    errdefer std.crypto.secureZero(u8, std.mem.asBytes(out));
    var r: Reader = .{ .bytes = bytes };
    try decodeInto(HistoryId, &r, &out.history);
    const count = try r.int(u16);
    if (count > events_per_message_max) return error.TooLong;
    out.records.len = count;
    for (out.records.items[0..count]) |*rec| try decodeRecord(&r, rec);
    try r.finish();
}

pub fn encodeReplyBodyV9(body: *const ReplyBody, buf: []u8) EncodeError![]u8 {
    return encodeReplyBodyOlder(9, body, buf);
}

pub noinline fn decodeReplyBodyV9(bytes: []const u8, out: *ReplyBody) DecodeError!void {
    return decodeReplyBodyOlder(9, bytes, out);
}

// ---------------------------------------------------------------------------------------------
// Protocol v8 compatibility codecs (shared by wire v8 negotiation and saved state v11 migration)
// ---------------------------------------------------------------------------------------------

pub fn portKindIsV8(kind: PortKind) bool {
    return switch (kind) {
        .oneshot_callback, .forward => true,
        .preview => false,
    };
}

pub fn errorCodeIsV8(code: ErrorCode) bool {
    return switch (code) {
        .port_grant_overlaps, .unknown_port_grant => false,
        .engine_unreachable, .version_unsupported, .unauthenticated, .invalid_input, .session_evicted, .number_too_low, .content_differs, .source_full, .table_full, .record_behind, .outcome_unknown, .not_allowed, .disk_too_small, .unknown_computer, .invalid_state, .operation_under_way, .computer_running, .invalid_host, .duplicate_secret_name, .empty_hosts, .unknown_secret, .unknown_checkpoint, .unknown_link, .port_busy, .expired, .unknown_port, .not_supported_in_mvp, .unknown_receipt, .write_failed, .state_damaged, .log_damaged, .driver_failed, .changed_since_shown, .unknown_extension, .shipped_with_ravine, .extension_enabled, .manifest_refused, .already_imported, .extension_installed, .extension_not_installed, .rule_id_taken, .unknown_panel, .panel_refused, .source_unreadable, .destination_exists, .import_too_large, .source_changed, .guest_disk_full, .nothing_to_import, .invalid_port, .service_granted, .unknown_service, .once_only => true,
    };
}

pub fn acceptedIsV8(accepted: *const Accepted) bool {
    return switch (tagOf(Accepted, accepted)) {
        .ports_granted, .ports_revoked => false,
        .unchanged, .op, .computer, .secret, .attachment, .checkpoint, .link, .link_callback, .link_denied, .port, .ask_dismissed, .extension_removed => true,
    };
}

pub fn replyIsV8(reply: *const Reply) bool {
    return switch (reply.*) {
        .accepted => |*a| acceptedIsV8(a),
        .refused => |code| errorCodeIsV8(code),
    };
}

/// Encodes `row` in protocol v8 / state v11 layout (no `granted_by` field).
pub fn encodePortRowV8(w: anytype, row: *const PortRow) EncodeError!void {
    try encode(w, PortId, &row.id);
    try encode(w, ComputerId, &row.computer);
    try encode(w, u16, &row.guest_port);
    try encode(w, u16, &row.host_port);
    try encode(w, PortKind, &row.kind);
    try encode(w, PortState, &row.state);
    try encode(w, u64, &row.expires_awake_ns);
}

/// Decodes a protocol v8 / state v11 `PortRow` and derives `granted_by` from its kind.
pub fn decodePortRowV8(r: *Reader, out: *PortRow) DecodeError!void {
    try decodeInto(PortId, r, &out.id);
    try decodeInto(ComputerId, r, &out.computer);
    try decodeInto(u16, r, &out.guest_port);
    try decodeInto(u16, r, &out.host_port);
    try decodeInto(PortKind, r, &out.kind);
    const granted: PortGrantedBy = switch (out.kind) {
        .oneshot_callback => .link,
        .forward => .you,
        .preview => return error.InvalidTag,
    };
    try decodeInto(PortState, r, &out.state);
    try decodeInto(u64, r, &out.expires_awake_ns);
    out.granted_by = granted;
}

/// Encodes `list` in protocol v8 `PortList` layout (rows only, skipping v9 `.preview` rows, no
/// `listeners` or `grants`).
pub fn encodePortListV8(w: anytype, list: *const PortList) EncodeError!void {
    var count: u16 = 0;
    for (list.rows.constSlice()) |*row| {
        if (portKindIsV8(row.kind)) count += 1;
    }
    try writeInt(w, u16, count);
    for (list.rows.constSlice()) |*row| {
        if (portKindIsV8(row.kind)) try encodePortRowV8(w, row);
    }
}

/// Decodes a protocol v8 `PortList`, leaving `listeners` and `grants` empty.
pub fn decodePortListV8(r: *Reader, out: *PortList) DecodeError!void {
    const count = try r.int(u16);
    if (count > 128) return error.TooLong;
    out.rows.len = count;
    for (out.rows.items[0..count]) |*row| try decodePortRowV8(r, row);
    out.listeners.len = 0;
    out.grants.len = 0;
}

fn outcomeIsV8(outcome: OperationOutcome) bool {
    return switch (outcome) {
        .done => true,
        .failed => |code| errorCodeIsV8(code),
    };
}

/// The events whose layout or codes an older protocol has otherwise, each by itself.
const EventV8Kind = enum { port_opening, v9_only, call_refused, operation_finished, files_imported, computer_state, common };

fn eventV8Kind(tag: std.meta.Tag(Event)) EventV8Kind {
    return switch (tag) {
        .port_opening => .port_opening,
        .listeners_changed, .port_granted, .port_revoked => .v9_only,
        .call_refused => .call_refused,
        .operation_finished => .operation_finished,
        .files_imported => .files_imported,
        .computer_state => .computer_state,
        .session_registered, .session_evicted, .computer_added, .computer_dropped, .computer_checkpoint, .network_mode, .host_allowed, .host_revoked, .secret_added, .secret_host, .secret_attached, .secret_detached, .secret_deleted, .link_requested, .link_resolved, .port_state, .port_closed, .operation_started, .computer_epochs, .host_read, .host_unread, .rule_added, .rule_removed, .ask_unlisted, .ask_line, .ask_line_closed, .extension_row, .extension_row_removed, .service_granted, .service_revoked => .common,
    };
}

/// The replies whose layout an older protocol has otherwise, each by itself.
const ReadReplyOlderKind = enum { ports_list, computers_list, computers_get, network_list_hosts, secrets_list, common };

fn readReplyOlderKind(tag: std.meta.Tag(ReadReply)) ReadReplyOlderKind {
    return switch (tag) {
        .ports_list => .ports_list,
        .computers_list => .computers_list,
        .computers_get => .computers_get,
        .network_list_hosts => .network_list_hosts,
        .secrets_list => .secrets_list,
        .engine_status, .ports_preview_key, .computers_ssh_info, .checkpoints_list, .checkpoints_diff, .links_list_pending, .record_query, .record_browse, .record_head, .record_verify, .receipts_list, .receipts_get, .receipts_export, .refused, .record_opinions, .network_list_rules, .network_list_asks, .extensions_list, .extensions_inspect, .extensions_import, .panels_list, .panels_show => .common,
    };
}

/// Whether `ev` existed in protocol v8 / state v11 (including its embedded error codes and port kind).
pub fn eventIsV8(ev: *const Event) bool {
    return switch (eventV8Kind(tagOf(Event, ev))) {
        .port_opening => portKindIsV8(constCaseOf(Event, "port_opening", ev).kind),
        .call_refused => errorCodeIsV8(constCaseOf(Event, "call_refused", ev).code),
        .operation_finished => outcomeIsV8(constCaseOf(Event, "operation_finished", ev).outcome),
        .files_imported => outcomeIsV8(constCaseOf(Event, "files_imported", ev).outcome),
        .v9_only => false,
        .computer_state, .common => true,
    };
}

/// Encodes `ev` in protocol v8 / state v11 layout. Caller must check `eventIsV8(ev)`.
pub fn encodeEventV8(w: anytype, ev: *const Event) EncodeError!void {
    const Tag = std.meta.Tag(Event);
    switch (eventV8Kind(tagOf(Event, ev))) {
        .port_opening => {
            try writeInt(w, u8, @backingInt(Tag.port_opening));
            try encodePortRowV8(w, constCaseOf(Event, "port_opening", ev));
        },
        .v9_only, .call_refused, .operation_finished, .files_imported, .computer_state, .common => try encodeEventV9(w, ev),
    }
}

/// Decodes a protocol v8 / state v11 `Event`, refusing v9-only tags, `.preview` ports, and v9 error codes.
pub fn decodeEventV8(r: *Reader, out: *Event) DecodeError!void {
    const Tag = std.meta.Tag(Event);
    const tag = std.enums.fromInt(Tag, try r.int(u8)) orelse return error.InvalidTag;
    errdefer std.crypto.secureZero(u8, std.mem.asBytes(out));
    switch (eventV8Kind(tag)) {
        .v9_only => return error.InvalidTag,
        .port_opening => {
            out.* = .{ .port_opening = undefined };
            try decodePortRowV8(r, caseOf(Event, "port_opening", out));
            return;
        },
        .computer_state => {
            out.* = .{ .computer_state = undefined };
            try decodeUncaused(ComputerStateChanged, r, caseOf(Event, "computer_state", out));
        },
        .call_refused, .operation_finished, .files_imported, .common => {
            try decodeUnionPayload(Event, tag, r, out);
            if (!eventIsV8(out)) return error.InvalidTag;
        },
    }
}

pub fn encodeEventRecordV8(w: anytype, rec: *const EventRecord) EncodeError!void {
    try encode(w, EventSeq, &rec.seq);
    try encode(w, bool, &rec.ends_input);
    try encodeEventV8(w, &rec.event);
}

pub fn decodeEventRecordV8(r: *Reader, out: *EventRecord) DecodeError!void {
    try decodeInto(EventSeq, r, &out.seq);
    try decodeInto(bool, r, &out.ends_input);
    try decodeEventV8(r, &out.event);
}

pub fn encodeEventsV8(events: *const Events, buf: []u8) EncodeError![]u8 {
    return encodeEventsOlder(events, buf, encodeEventRecordV8);
}

pub noinline fn decodeEventsV8(bytes: []const u8, out: *Events) DecodeError!void {
    return decodeEventsOlder(bytes, out, decodeEventRecordV8);
}

pub fn encodeReplyBodyV8(body: *const ReplyBody, buf: []u8) EncodeError![]u8 {
    return encodeReplyBodyOlder(8, body, buf);
}

pub noinline fn decodeReplyBodyV8(bytes: []const u8, out: *ReplyBody) DecodeError!void {
    return decodeReplyBodyOlder(8, bytes, out);
}

/// Encodes a reply in the layout of protocol `older`, 8 or 9.
fn encodeReplyBodyOlder(comptime older: u16, body: *const ReplyBody, buf: []u8) EncodeError![]u8 {
    var w: BufferWriter = .{ .buf = buf };
    const Tag = std.meta.Tag(ReplyBody);
    switch (tagOf(ReplyBody, body)) {
        .call, .stop_engine => try encode(&w, ReplyBody, body),
        .read => {
            const read_reply = constCaseOf(ReplyBody, "read", body);
            const RTag = std.meta.Tag(ReadReply);
            switch (readReplyOlderKind(tagOf(ReadReply, read_reply))) {
                .ports_list => if (older == 8) {
                    try writeInt(&w, u8, @backingInt(Tag.read));
                    try writeInt(&w, u8, @backingInt(RTag.ports_list));
                    try encodePortListV8(&w, constCaseOf(ReadReply, "ports_list", read_reply));
                } else try encode(&w, ReplyBody, body),
                .computers_list => {
                    try writeInt(&w, u8, @backingInt(Tag.read));
                    try writeInt(&w, u8, @backingInt(RTag.computers_list));
                    try encodeListUncaused(&w, &constCaseOf(ReadReply, "computers_list", read_reply).rows);
                },
                .computers_get => {
                    try writeInt(&w, u8, @backingInt(Tag.read));
                    try writeInt(&w, u8, @backingInt(RTag.computers_get));
                    try encodeUncaused(&w, ComputerSummary, constCaseOf(ReadReply, "computers_get", read_reply));
                },
                .network_list_hosts => {
                    try writeInt(&w, u8, @backingInt(Tag.read));
                    try writeInt(&w, u8, @backingInt(RTag.network_list_hosts));
                    try encodeHostListsV9(&w, constCaseOf(ReadReply, "network_list_hosts", read_reply));
                },
                .secrets_list => {
                    try writeInt(&w, u8, @backingInt(Tag.read));
                    try writeInt(&w, u8, @backingInt(RTag.secrets_list));
                    try encodeSecretListV9(&w, constCaseOf(ReadReply, "secrets_list", read_reply));
                },
                .common => try encode(&w, ReplyBody, body),
            }
        },
    }
    return w.written();
}

/// Decodes a reply in the layout of protocol `older`, 8 or 9.
fn decodeReplyBodyOlder(comptime older: u16, bytes: []const u8, out: *ReplyBody) DecodeError!void {
    errdefer std.crypto.secureZero(u8, std.mem.asBytes(out));
    var r: Reader = .{ .bytes = bytes };
    const Tag = std.meta.Tag(ReplyBody);
    const tag = std.enums.fromInt(Tag, try r.int(u8)) orelse return error.InvalidTag;
    switch (tag) {
        .call => {
            out.* = .{ .call = undefined };
            const call_reply = caseOf(ReplyBody, "call", out);
            try decodeInto(Reply, &r, call_reply);
            if (older == 8 and !replyIsV8(call_reply)) return error.InvalidTag;
        },
        .stop_engine => {
            out.* = .{ .stop_engine = undefined };
            const stop = caseOf(ReplyBody, "stop_engine", out);
            try decodeInto(EngineStopReply, &r, stop);
            switch (stop.*) {
                .stopping => {},
                .refused => |code| if (older == 8 and !errorCodeIsV8(code)) return error.InvalidTag,
            }
        },
        .read => {
            out.* = .{ .read = undefined };
            const rr = caseOf(ReplyBody, "read", out);
            const RTag = std.meta.Tag(ReadReply);
            const rtag = std.enums.fromInt(RTag, try r.int(u8)) orelse return error.InvalidTag;
            switch (readReplyOlderKind(rtag)) {
                .ports_list => {
                    rr.* = .{ .ports_list = undefined };
                    const list = caseOf(ReadReply, "ports_list", rr);
                    if (older == 8) try decodePortListV8(&r, list) else try decodeInto(PortList, &r, list);
                },
                .computers_list => {
                    rr.* = .{ .computers_list = undefined };
                    try decodeListUncaused(&r, &caseOf(ReadReply, "computers_list", rr).rows);
                },
                .computers_get => {
                    rr.* = .{ .computers_get = undefined };
                    try decodeUncaused(ComputerSummary, &r, caseOf(ReadReply, "computers_get", rr));
                },
                .network_list_hosts => {
                    rr.* = .{ .network_list_hosts = undefined };
                    try decodeHostListsV9(&r, caseOf(ReadReply, "network_list_hosts", rr));
                },
                .secrets_list => {
                    rr.* = .{ .secrets_list = undefined };
                    try decodeSecretListV9(&r, caseOf(ReadReply, "secrets_list", rr));
                },
                .common => {
                    try decodeUnionPayload(ReadReply, rtag, &r, rr);
                    if (older == 8) switch (rtag) {
                        .refused => if (!errorCodeIsV8(constCaseOf(ReadReply, "refused", rr).*)) return error.InvalidTag,
                        .extensions_import => switch (constCaseOf(ReadReply, "extensions_import", rr).*) {
                            .imported => {},
                            .refused => |*ref| if (!errorCodeIsV8(ref.code)) return error.InvalidTag,
                        },
                        .engine_status, .ports_preview_key, .computers_list, .computers_get, .computers_ssh_info, .network_list_hosts, .secrets_list, .checkpoints_list, .checkpoints_diff, .links_list_pending, .ports_list, .record_query, .record_browse, .record_head, .record_verify, .receipts_list, .receipts_get, .receipts_export, .record_opinions, .network_list_rules, .network_list_asks, .extensions_list, .extensions_inspect, .panels_list, .panels_show => {},
                    };
                },
            }
        },
    }
    try r.finish();
}

comptime {
    const read_fields = @typeInfo(Read).@"struct".field_names;
    if (read_fields.len != 2 or !std.mem.eql(u8, read_fields[0], "history") or !std.mem.eql(u8, read_fields[1], "call")) {
        @compileError("a read is its history, then its call");
    }
    const imp_fields = @typeInfo(ExtensionImport).@"struct".field_names;
    if (imp_fields.len != 1 or !std.mem.eql(u8, imp_fields[0], "manifest")) {
        @compileError("ExtensionImport must hold only manifest");
    }
}

/// The payload type of `group.action` inside `ReadCall`.
pub fn ReadActionPayload(
    comptime group: std.meta.Tag(ReadCall),
    comptime action: std.meta.Tag(@FieldType(ReadCall, @tagName(group))),
) type {
    return @FieldType(@FieldType(ReadCall, @tagName(group)), @tagName(action));
}

/// Encodes a `Read` for `history` and `group.action` directly into `out`, producing the exact
/// wire bytes of `encodeRead` without materializing a 64 KiB `ReadCall` union.
pub fn encodeReadAction(
    history: HistoryId,
    comptime group: std.meta.Tag(ReadCall),
    comptime action: std.meta.Tag(@FieldType(ReadCall, @tagName(group))),
    payload: *const ReadActionPayload(group, action),
    out: []u8,
) EncodeError![]u8 {
    const GroupUnion = @FieldType(ReadCall, @tagName(group));
    const Payload = @FieldType(GroupUnion, @tagName(action));
    var w: BufferWriter = .{ .buf = out };
    try encode(&w, HistoryId, &history);
    try writeInt(&w, @typeInfo(std.meta.Tag(ReadCall)).@"enum".tag_type, @backingInt(group));
    try writeInt(&w, @typeInfo(std.meta.Tag(GroupUnion)).@"enum".tag_type, @backingInt(action));
    try encode(&w, Payload, payload);
    return w.written();
}

/// Encodes an `extensions.import` read directly from raw `manifest` bytes into `out`, without
/// materializing a 64 KiB `ManifestBytes` or `ReadCall`.
pub fn encodeReadExtensionImport(history: HistoryId, manifest: []const u8, out: []u8) (EncodeError || error{TooLong})![]u8 {
    if (manifest.len > ManifestBytes.capacity) return error.TooLong;
    var w: BufferWriter = .{ .buf = out };
    try encode(&w, HistoryId, &history);
    try writeInt(&w, @typeInfo(std.meta.Tag(ReadCall)).@"enum".tag_type, @backingInt(std.meta.Tag(ReadCall).extensions));
    try writeInt(&w, @typeInfo(std.meta.Tag(ExtensionsRead)).@"enum".tag_type, @backingInt(std.meta.Tag(ExtensionsRead).import));
    try writeInt(&w, u16, @intCast(manifest.len));
    try w.writeAll(manifest);
    return w.written();
}

/// Encodes the `Read` of `history` and `c` into `buf`, as `encodeToBuffer(Read, ...)` does, from
/// the call where it is: a `Read` built to encode would copy the call, the size of its largest
/// case (an extension's manifest), onto the stack of the caller.
pub fn encodeRead(history: HistoryId, c: *const ReadCall, buf: []u8) EncodeError![]u8 {
    var w: BufferWriter = .{ .buf = buf };
    try encode(&w, HistoryId, &history);
    try encode(&w, ReadCall, c);
    return w.written();
}

pub fn digest(comptime T: type, value: *const T) [32]u8 {
    var w: HashWriter = .{};
    encode(&w, T, value) catch |err| switch (err) {
        // A HashWriter has no end, so it never runs out of space.
        error.NoSpace => {},
    };
    return w.final();
}

/// The largest encoding of any value of `T`.
pub fn maxEncodedSize(comptime T: type) usize {
    @setEvalBranchQuota(100_000);
    return switch (@typeInfo(T)) {
        .void => 0,
        .bool => 1,
        .int => @sizeOf(T),
        .@"enum" => |e| @sizeOf(e.tag_type),
        .optional => |o| 1 + maxEncodedSize(o.child),
        .array => |a| a.len * maxEncodedSize(a.child),
        .@"struct" => |s| if (@hasDecl(T, "max_encoded_size")) T.max_encoded_size else blk: {
            var total: usize = 0;
            for (s.field_types) |F| total += maxEncodedSize(F);
            break :blk total;
        },
        .@"union" => |u| blk: {
            var largest: usize = 0;
            for (u.field_types) |F| largest = @max(largest, maxEncodedSize(F));
            break :blk @sizeOf(@typeInfo(u.tag_type.?).@"enum".tag_type) + largest;
        },
        .type, .noreturn, .float, .pointer, .comptime_float, .comptime_int, .undefined, .null => unsupported(T),
        .error_union, .error_set, .@"fn", .@"opaque", .frame, .@"anyframe", .vector => unsupported(T),
        .enum_literal, .spirv => unsupported(T),
    };
}

fn unsupported(comptime T: type) noreturn {
    @compileError("the protocol codec has no encoding for " ++ @typeName(T));
}

comptime {
    for (std.enums.values(Kind)) |kind| {
        if (maxEncodedSize(Body(kind)) > body_size_max) {
            @compileError("a message body can exceed the frame limit: " ++ @tagName(kind));
        }
    }
}

// ---------------------------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------------------------

const testing = std.testing;

test "a header round-trips and its reserved bytes must be zero" {
    const h: Header = .{ .version = version, .kind = .request, .body_size = 3, .body_crc = crc32c("abc"), .session = 7, .number = 9 };
    var bytes: [header_size]u8 = undefined;
    encodeHeader(h, &bytes);
    const back = try decodeHeader(&bytes);
    try testing.expectEqual(h, back);
    try checkFrame(back, "abc");
    try testing.expectError(error.CrcMismatch, checkFrame(back, "abd"));

    // The nonce a message echoes travels in the header's last 32 bytes.
    var echoed = h;
    echoed.nonce = @splat(9);
    encodeHeader(echoed, &bytes);
    try testing.expectEqual(echoed, try decodeHeader(&bytes));
    encodeHeader(h, &bytes);

    var bad = bytes;

    // Versions outside `versions_read` (8, 9, 10) are refused on non-hello frames.
    for ([_]u16{ 1, 2, 3, 4, 5, 6, 7, 11 }) |other| {
        bad = bytes;
        std.mem.writeInt(u16, bad[4..6], other, .little);
        try testing.expectError(error.VersionUnsupported, decodeHeader(&bad));
    }
    // Versions 8 and 9 are accepted on any frame, as `versions_read` holds `{ 8, 9, 10 }`.
    for ([_]u16{ 8, 9 }) |older| {
        bad = bytes;
        std.mem.writeInt(u16, bad[4..6], older, .little);
        try testing.expectEqual(older, (try decodeHeader(&bad)).version);
    }
    // `hello` frames with any version >= 1 decode so handshake version negotiation inspects `Hello.versions`.
    for ([_]u16{ 1, 7, 8, 9, 10, 11 }) |ver| {
        const hh: Header = .{ .version = ver, .kind = .hello, .body_size = 0, .body_crc = crc32c(""), .session = 0, .number = 0 };
        encodeHeader(hh, &bad);
        try testing.expectEqual(ver, (try decodeHeader(&bad)).version);
    }
    const zero_hello: Header = .{ .version = 0, .kind = .hello, .body_size = 0, .body_crc = crc32c(""), .session = 0, .number = 0 };
    encodeHeader(zero_hello, &bad);
    try testing.expectError(error.VersionUnsupported, decodeHeader(&bad));

    try testing.expectEqual(@as(?u16, 8), negotiateVersion(&.{ 7, 8 }));
    try testing.expectEqual(@as(?u16, 9), negotiateVersion(&.{ 8, 9 }));
    try testing.expectEqual(@as(?u16, 10), negotiateVersion(&.{ 8, 9, 10 }));
    try testing.expectEqual(@as(?u16, 10), negotiateVersion(&.{ 9, 10, 11 }));
    try testing.expectEqual(@as(?u16, null), negotiateVersion(&.{7}));
    try testing.expectEqual(@as(?u16, null), negotiateVersion(&.{11}));
    try testing.expectEqual(@as(?u16, null), negotiateVersion(&.{}));

    try testing.expectEqual(FrameVerdict{ .refuse = .version_unsupported }, headerVerdict(error.VersionUnsupported));

    bad = bytes;
    std.mem.writeInt(u32, bad[8..12], body_size_max + 1, .little);
    try testing.expectError(error.BodyTooLarge, decodeHeader(&bad));

    bad = bytes;
    bad[0] = 'X';
    try testing.expectError(error.BadMagic, decodeHeader(&bad));

    bad = bytes;
    std.mem.writeInt(u16, bad[6..8], 99, .little);
    try testing.expectError(error.UnknownKind, decodeHeader(&bad));
}

test "CRC-32C is the Castagnoli checksum" {
    try testing.expectEqual(@as(u32, 0xe3069283), crc32c("123456789"));
}

test "a call round-trips and unknown tags and trailing bytes are refused" {
    const call: MutationCall = .{ .network = .{ .allow_host = .{
        .computer = ids.make(ComputerId, 3),
        .host = try Host.init("api.example.com"),
    } } };
    var buf: [512]u8 = undefined;
    const bytes = try encodeToBuffer(MutationCall, &call, &buf);
    var back: MutationCall = undefined;
    try decodeAll(MutationCall, bytes, &back);
    try testing.expectEqualSlices(u8, bytes, try encodeToBuffer(MutationCall, &back, buf[256..]));

    var longer: [513]u8 = undefined;
    @memcpy(longer[0..bytes.len], bytes);
    longer[bytes.len] = 0;
    try testing.expectError(error.TrailingBytes, decodeAll(MutationCall, longer[0 .. bytes.len + 1], &back));

    var bad_group = buf;
    bad_group[0] = 42;
    try testing.expectError(error.InvalidTag, decodeAll(MutationCall, bad_group[0..bytes.len], &back));

    try testing.expectError(error.Truncated, decodeAll(MutationCall, bytes[0 .. bytes.len - 1], &back));
}

test "a whole buffer refused for its trailing bytes leaves nothing of what it decoded" {
    var hosts: SecretHosts = .{};
    try hosts.append(try Host.init("api.github.com"));
    const req: Request = .{ .history = @fromBackingInt(7), .call = .{ .secrets = .{ .add = .{
        .name = try SecretName.init("github"),
        .allowed_hosts = hosts,
        .value = try SecretValue.init("ghp_TRAILING_value"),
    } } } };
    var buf: [1024]u8 = undefined;
    const bytes = try encodeToBuffer(Request, &req, &buf);
    buf[bytes.len] = 0;
    var out: Request = undefined;
    try testing.expectError(error.TrailingBytes, decodeAll(Request, buf[0 .. bytes.len + 1], &out));
    try testing.expect(std.mem.allEqual(u8, std.mem.asBytes(&out), 0));
    // A value cut short is wiped too, and decodes whole once it is.
    try testing.expectError(error.Truncated, decodeAll(Request, bytes[0 .. bytes.len - 3], &out));
    try testing.expect(std.mem.allEqual(u8, std.mem.asBytes(&out), 0));
    try decodeAll(Request, bytes, &out);
    try testing.expectEqualStrings("ghp_TRAILING_value", out.call.secrets.add.value.slice());
}

test "a secret's digest is its keyed HMAC-SHA256" {
    const key: [32]u8 = @splat(9);
    var expected: [32]u8 = undefined;
    std.crypto.auth.hmac.sha2.HmacSha256.create(&expected, "ghp_value", &key);
    try testing.expectEqualSlices(u8, &expected, &secretValueDigest(&key, "ghp_value"));
}

test "text longer than its bound is refused when read" {
    var buf: [8]u8 = undefined;
    std.mem.writeInt(u16, buf[0..2], 3, .little);
    @memcpy(buf[2..5], "abc");
    var t: Text(2, .label) = undefined;
    try testing.expectError(error.TooLong, decodeAll(Text(2, .label), buf[0..5], &t));
    try testing.expectError(error.TooLong, Text(2, .label).init("abc"));
}

test "texts of the same bound and different kinds are different types" {
    comptime {
        for ([_]type{ SecretName, EnvVar, Label }) |A| {
            for ([_]type{ SecretName, EnvVar, Label }) |B| {
                if ((A == B) != (A.text_kind == B.text_kind)) @compileError("two kinds of text share a type");
            }
        }
        if (Url == Path or RecordText == ChunkBytes) @compileError("two kinds of text share a type");
    }
    // The bytes on the wire do not carry the kind: only the type does.
    const name = try SecretName.init("TOKEN");
    const env_var = try EnvVar.init("TOKEN");
    var a: [16]u8 = undefined;
    var b: [16]u8 = undefined;
    try testing.expectEqualSlices(u8, try encodeToBuffer(SecretName, &name, &a), try encodeToBuffer(EnvVar, &env_var, &b));
}

test "a read never decodes as a mutating call, nor a mutating call as a read" {
    var buf: [512]u8 = undefined;
    // A read keeps the bytes protocol v1 gives it: its group, then its action.
    const list: ReadCall = .{ .computers = .list };
    const list_bytes = try encodeToBuffer(ReadCall, &list, &buf);
    try testing.expectEqualSlices(u8, &.{ @backingInt(Group.computers), 2 }, list_bytes);
    var mutation: MutationCall = undefined;
    try testing.expectError(error.InvalidTag, decodeAll(MutationCall, list_bytes, &mutation));

    const close: MutationCall = .{ .ports = .{ .close = .{ .port = ids.make(PortId, 1) } } };
    const close_bytes = try encodeToBuffer(MutationCall, &close, &buf);
    try testing.expectEqualSlices(u8, &.{ @backingInt(Group.ports), 3 }, close_bytes[0..2]);
    var read: ReadCall = undefined;
    try testing.expectError(error.InvalidTag, decodeAll(ReadCall, close_bytes, &read));

    // A group with no mutating call, and the stream that has a message of its own, are no call.
    try testing.expectError(error.InvalidTag, decodeAll(MutationCall, &.{ @backingInt(Group.record), 2 }, &mutation));
    try testing.expectError(error.InvalidTag, decodeAll(ReadCall, &.{ @backingInt(Group.engine), 3 }, &read));
}

test "a read encoded from where its call is reads as the same bytes as a whole Read" {
    const gpa = testing.allocator;
    const history = ids.make(HistoryId, 0x0102_0304_0506_0708);
    const read = try gpa.create(Read);
    defer gpa.destroy(read);
    const a = try gpa.alloc(u8, body_size_max);
    defer gpa.free(a);
    const b = try gpa.alloc(u8, body_size_max);
    defer gpa.free(b);

    read.* = .{ .history = history, .call = .{ .computers = .list } };
    const list_whole = try encodeToBuffer(Read, read, a);
    try testing.expectEqualSlices(u8, list_whole, try encodeRead(history, &read.call, b));
    const empty: void = {};
    try testing.expectEqualSlices(u8, list_whole, try encodeReadAction(history, .computers, .list, &empty, b));

    const rlist: ReceiptsList = .{ .computer = ids.make(ComputerId, 9), .since_ns = -5, .until_ns = null, .after = ids.make(ReceiptId, 4) };
    read.* = .{ .history = history, .call = .{ .receipts = .{ .list = rlist } } };
    const rlist_whole = try encodeToBuffer(Read, read, a);
    try testing.expectEqualSlices(u8, rlist_whole, try encodeRead(history, &read.call, b));
    try testing.expectEqualSlices(u8, rlist_whole, try encodeReadAction(history, .receipts, .list, &rlist, b));

    // The largest read: a manifest as long as one can be.
    read.* = .{ .history = history, .call = .{ .extensions = .{ .import = .{ .manifest = .{} } } } };
    const m = &read.call.extensions.import.manifest;
    for (&m.bytes, 0..) |*byte, i| byte.* = @truncate(i *% 31 +% 7);
    m.len = ManifestBytes.capacity;
    const whole = try encodeToBuffer(Read, read, a);
    try testing.expectEqualSlices(u8, whole, try encodeRead(history, &read.call, b));
    try testing.expectEqualSlices(u8, whole, try encodeReadExtensionImport(history, m.slice(), b));
    try testing.expectError(error.TooLong, encodeReadExtensionImport(history, a[0 .. @as(usize, ManifestBytes.capacity) + 1], b));

    // A buffer one byte short is refused, as it is for the whole Read.
    try testing.expectError(error.NoSpace, encodeRead(history, &read.call, b[0 .. whole.len - 1]));
    try testing.expectError(error.NoSpace, encodeReadExtensionImport(history, m.slice(), b[0 .. whole.len - 1]));
}

test "v8 codecs reject v9 error codes and v9 accepted reply tags" {
    var buf: [512]u8 = undefined;
    const v9_refused: Event = .{ .call_refused = .{ .session = ids.make(SessionId, 1), .number = 1, .code = .port_grant_overlaps } };
    try testing.expect(!eventIsV8(&v9_refused));
    const ev_bytes = try encodeToBuffer(Event, &v9_refused, &buf);
    var ev_out: Event = undefined;
    var r: Reader = .{ .bytes = ev_bytes };
    try testing.expectError(error.InvalidTag, decodeEventV8(&r, &ev_out));

    const v9_op_fail: Event = .{ .operation_finished = .{ .op = ids.make(OperationId, 1), .outcome = .{ .failed = .unknown_port_grant }, .computer = null } };
    try testing.expect(!eventIsV8(&v9_op_fail));

    const reply_out = try testing.allocator.create(ReplyBody);
    defer testing.allocator.destroy(reply_out);
    const v9_call: ReplyBody = .{ .call = .{ .accepted = .{ .ports_granted = .{ .computer = ids.make(ComputerId, 1), .first = 3000, .last = 3001 } } } };
    try testing.expectError(error.InvalidTag, decodeReplyBodyV8(try encodeToBuffer(ReplyBody, &v9_call, &buf), reply_out));
    const v9_err_call: ReplyBody = .{ .call = .{ .refused = .unknown_port_grant } };
    try testing.expectError(error.InvalidTag, decodeReplyBodyV8(try encodeToBuffer(ReplyBody, &v9_err_call, &buf), reply_out));
    const v9_read_refused: ReplyBody = .{ .read = .{ .refused = .port_grant_overlaps } };
    try testing.expectError(error.InvalidTag, decodeReplyBodyV8(try encodeToBuffer(ReplyBody, &v9_read_refused, &buf), reply_out));
}

test "protocol 9 has every word of why a computer is paused left out, and nothing else changed" {
    const gpa = testing.allocator;
    var buf: [1024]u8 = undefined;
    const paused: Event = .{ .computer_state = .{ .computer = ids.make(ComputerId, 7), .state = .paused, .pause_cause = .disk_full } };
    var w: BufferWriter = .{ .buf = &buf };
    try encodeEventV9(&w, &paused);
    // The event's number, the computer, its state: what protocol 9 always had.
    try testing.expectEqualSlices(u8, &.{ @backingInt(std.meta.Tag(Event).computer_state), 7, 0, 0, 0, 0, 0, 0, 0, @backingInt(ComputerState.paused) }, w.written());
    inline for (.{ decodeEventV9, decodeEventV8 }) |decodeOlder| {
        var r: Reader = .{ .bytes = w.written() };
        var out: Event = undefined;
        try decodeOlder(&r, &out);
        try r.finish();
        try testing.expectEqual(ComputerState.paused, out.computer_state.state);
        try testing.expectEqual(null, out.computer_state.pause_cause);
    }

    const body = try gpa.create(ReplyBody);
    defer gpa.destroy(body);
    const back = try gpa.create(ReplyBody);
    defer gpa.destroy(back);
    const out_buf = try gpa.alloc(u8, comptime maxEncodedSize(ReplyBody));
    defer gpa.free(out_buf);
    const summary: ComputerSummary = .{
        .id = ids.make(ComputerId, 7),
        .name = try ComputerName.init("work"),
        .state = .paused,
        .network_mode = .limited,
        .ssh_alias = try SshAlias.init("work"),
        .last_checkpoint = null,
        .parent_computer = null,
        .parent_checkpoint = null,
        .op = null,
        .pause_cause = .disk_failed,
    };
    body.* = .{ .read = .{ .computers_get = summary } };
    const whole = (try encodeToBuffer(ReplyBody, body, out_buf)).len;
    inline for (.{ encodeReplyBodyV9, encodeReplyBodyV8 }, .{ decodeReplyBodyV9, decodeReplyBodyV8 }) |encodeOlder, decodeOlder| {
        const bytes = try encodeOlder(body, out_buf);
        // A cause is one byte that says there is one, then the cause.
        try testing.expectEqual(whole - 2, bytes.len);
        try decodeOlder(bytes, back);
        try testing.expectEqual(ComputerState.paused, back.read.computers_get.state);
        try testing.expectEqual(null, back.read.computers_get.pause_cause);
    }
    body.* = .{ .read = .{ .computers_list = .{ .rows = .{} } } };
    for (0..2) |_| try body.read.computers_list.rows.append(summary);
    inline for (.{ encodeReplyBodyV9, encodeReplyBodyV8 }, .{ decodeReplyBodyV9, decodeReplyBodyV8 }) |encodeOlder, decodeOlder| {
        try decodeOlder(try encodeOlder(body, out_buf), back);
        try testing.expectEqual(2, back.read.computers_list.rows.len);
        for (back.read.computers_list.rows.constSlice()) |*row| {
            try testing.expectEqual(null, row.pause_cause);
            try testing.expect(row.name.eql(&summary.name));
        }
    }
}

test "an older protocol is sent the hosts of a computer without how many are left out" {
    const gpa = testing.allocator;
    const body = try gpa.create(ReplyBody);
    defer gpa.destroy(body);
    const back = try gpa.create(ReplyBody);
    defer gpa.destroy(back);
    const size = comptime maxEncodedSize(ReplyBody);
    const bufs = try gpa.alloc(u8, 3 * size);
    defer gpa.free(bufs);
    body.* = .{ .read = .{ .network_list_hosts = .{ .allowed = .{}, .read = .{}, .seen = .{}, .denied = .{}, .seen_left_out = 210, .denied_left_out = 3 } } };
    const lists = &body.read.network_list_hosts;
    try lists.seen.append(try Host.init("pypi.org"));
    try lists.denied.append(try Host.init("evil.example"));
    try lists.services.append(.{ .port = 5432, .name = try ServiceName.init("db"), .grant = 1 });
    const whole = try encodeToBuffer(ReplyBody, body, bufs[0..size]);
    try decodeAll(ReplyBody, whole, back);
    try testing.expectEqualSlices(u8, whole, try encodeToBuffer(ReplyBody, back, bufs[size..][0..size]));
    lists.seen_left_out = 0;
    lists.denied_left_out = 0;
    const unsaid = try encodeToBuffer(ReplyBody, body, bufs[0..size]);
    inline for (.{ encodeReplyBodyV9, encodeReplyBodyV8 }, .{ decodeReplyBodyV9, decodeReplyBodyV8 }) |encodeOlder, decodeOlder| {
        const bytes = try encodeOlder(body, bufs[size..][0..size]);
        try testing.expectEqual(unsaid.len - 2 * 4, bytes.len);
        try decodeOlder(bytes, back);
        try testing.expectEqualSlices(u8, unsaid, try encodeToBuffer(ReplyBody, back, bufs[2 * size ..]));
    }
}

test "an older protocol is sent the secrets without which of them has no value" {
    const gpa = testing.allocator;
    const body = try gpa.create(ReplyBody);
    defer gpa.destroy(body);
    const back = try gpa.create(ReplyBody);
    defer gpa.destroy(back);
    const size = comptime maxEncodedSize(ReplyBody);
    const bufs = try gpa.alloc(u8, 3 * size);
    defer gpa.free(bufs);
    body.* = .{ .read = .{ .secrets_list = .{ .rows = .{}, .next = ids.make(SecretId, 2) } } };
    const rows = &body.read.secrets_list.rows;
    for ([_][]const u8{ "github", "openai" }, 1..) |name, id| {
        try rows.append(.{ .id = ids.make(SecretId, id), .name = try SecretName.init(name), .allowed_hosts = .{}, .attached_computers = .{}, .value_missing = id == 1 });
        try rows.items[id - 1].allowed_hosts.append(try Host.init("api.example.com"));
    }
    const whole = try encodeToBuffer(ReplyBody, body, bufs[0..size]);
    try decodeAll(ReplyBody, whole, back);
    try testing.expect(back.read.secrets_list.rows.items[0].value_missing);
    rows.items[0].value_missing = false;
    const unsaid = try encodeToBuffer(ReplyBody, body, bufs[0..size]);
    inline for (.{ encodeReplyBodyV9, encodeReplyBodyV8 }, .{ decodeReplyBodyV9, decodeReplyBodyV8 }) |encodeOlder, decodeOlder| {
        const bytes = try encodeOlder(body, bufs[size..][0..size]);
        try testing.expectEqual(unsaid.len - 2, bytes.len);
        try decodeOlder(bytes, back);
        try testing.expectEqualSlices(u8, unsaid, try encodeToBuffer(ReplyBody, back, bufs[2 * size ..]));
    }
}

test "an accepted reply holds what its call names and nothing else" {
    var buf: [512]u8 = undefined;
    const started: Reply = .{ .accepted = .{ .op = ids.make(OperationId, 7) } };
    const bytes = try encodeToBuffer(Reply, &started, &buf);
    // The reply's case, the shape of what was accepted, then the operation.
    try testing.expectEqual(@as(usize, 1 + 1 + 8), bytes.len);
    var back: Reply = undefined;
    try decodeAll(Reply, bytes, &back);
    try testing.expectEqual(ids.make(OperationId, 7), back.accepted.op);
}

test "crc32c matches CRC-32/ISCSI across all lengths and alignments" {
    try testing.expectEqual(@as(u32, 0xE306_9283), crc32c("123456789"));
    var buf: [64]u8 = undefined;
    for (&buf, 0..) |*b, i| b.* = @truncate(i *% 37 +% 11);
    for (0..buf.len + 1) |len| {
        var ref = std.hash.crc.@"CRC-32/ISCSI".init();
        ref.update(buf[0..len]);
        try testing.expectEqual(ref.final(), crc32c(buf[0..len]));
    }
}

test "PreviewKey is never decoded through decodeSmallCase stack temporary" {
    try testing.expect(!comptime usesSmallCase(ReadReply, PreviewKey));
    try testing.expect(!comptime usesSmallCase(PreviewKey, PreviewKeyText));
    try testing.expect(!comptime usesSmallCase(ReplyBody, ReadReply));
    // Events hold no secrets or preview keys and keep the small-case path.
    try testing.expect(comptime usesSmallCase(Event, @FieldType(Event, "computer_dropped")));
}
