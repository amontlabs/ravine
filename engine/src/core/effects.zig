//! Effects ask a driver to act (`engine-shape`). An effect has no return value: its result comes
//! back later as a driver result, an input like any other.

const api = @import("../protocol/api.zig");
const ids = @import("ids.zig");
const limits = @import("limits.zig");

pub const SetupComputer = struct {
    computer: ids.ComputerId,
    name: api.ComputerName,
    network_mode: api.NetworkMode,
};
pub const CreateCheckpoint = struct {
    computer: ids.ComputerId,
    checkpoint: ids.CheckpointId,
    label: ?api.Label,
    /// Why it is taken: asked for, or the save a restore or a drop takes first.
    trigger: api.CheckpointTrigger,
};
/// A start launches the helper of generation `helper_gen`, with the policy numbered
/// `policy_epoch`, which it reads whole from the computer's lease.
pub const StartComputer = struct { computer: ids.ComputerId, helper_gen: u32, policy_epoch: u64 };

/// How often an effect was asked again, up to `limits.retries_max`, and the awake time before
/// which it is not: a failed one waits longer at each try, up to `limits.retry_wait_max_ns`.
pub const Retry = struct {
    tries: u8 = 0,
    /// Null while the effect is out with its driver.
    wait_until: ?u64 = null,
};
/// A restore swaps the computer's disk for `checkpoint`'s, once `save` holds where it was. The
/// swap is this effect's own: its id marks it on disk, so it runs once.
pub const RestoreCheckpoint = struct {
    computer: ids.ComputerId,
    checkpoint: ids.CheckpointId,
    save: ids.CheckpointId,
    /// The generation of the helper the computer runs under once restored.
    helper_gen: u32,
};
/// A change of a computer's policy, and the number it takes. The helper confirms the number
/// once it applies it.
pub fn Policy(comptime Change: type) type {
    return struct {
        change: Change,
        epoch: u64,
        /// Whether the change narrows what the computer may do: in force from the call on, and
        /// asked again until applied.
        narrowing: bool = false,
        retry: Retry = .{},
    };
}
/// The secret is wiped from every helper that held it: the effect ends once each of `holders`
/// confirmed.
pub const DeleteSecret = struct {
    secret: ids.SecretId,
    holders: api.List(ids.ComputerId, limits.computers),
    retry: Retry = .{},
};
pub const ForkComputer = struct {
    source: ids.ComputerId,
    checkpoint: ids.CheckpointId,
    fork: ids.ComputerId,
    name: api.ComputerName,
};
pub const OpenLink = struct { link: ids.LinkId, computer: ids.ComputerId, url: api.Url };
/// Binds `host_port` of your Mac to the computer: a forward to `guest_port`, the computer's
/// preview proxy, or a sign-in's callback. `helper_gen` is the computer's helper when the port's
/// row was made: a helper of any other generation binds nothing.
pub const OpenPort = struct {
    port: ids.PortId,
    computer: ids.ComputerId,
    guest_port: u16,
    host_port: u16,
    kind: api.PortKind,
    helper_gen: u32,
};
/// Your answer to an ask line, for the helper that holds its request. One the helper did not
/// take leaves the line unanswered, for you to answer again.
pub const AnswerAsk = struct {
    computer: ids.ComputerId,
    fingerprint: [32]u8,
    line: u32,
    action: api.AskAction,
    /// The rule version the answer is given under: an Allow & add or an Always deny carries the
    /// number of the rule change it makes (`AnswerVersionFence`).
    version: u64,
    /// An answer whose reply was lost is sent again, the same, until the helper says it holds
    /// it or refuses it.
    retry: Retry = .{},
};
/// What an extension's change does on a computer (`importing-an-extension`).
pub const ExtensionAction = enum(u8) {
    /// Its first activation there: the staged hosts, read hosts and rules are added, and the
    /// computer gets a row of it, enabled.
    install = 1,
    /// Its rules on the computer are taken out; its hosts stay.
    disable = 2,
    /// Installed and disabled there, it is enabled again: the staged parts are added again.
    enable = 3,
};

/// An extension's change of one computer's policy. An install or an enable adds what the core
/// staged for it (`State.extension_staging`); a disable takes out the computer's rules whose
/// extension is `id`. The driver builds the policy it asks for from the state, with this change
/// in.
pub const ExtensionChange = struct {
    computer: ids.ComputerId,
    id: api.ExtensionId,
    /// The digest of the manifest installed or enabled; of the row's, for a disable.
    digest: [32]u8,
    action: ExtensionAction,
};

/// A copy of a file or a folder of your Mac into a running computer, once
/// (`files-imported-from-your-mac`). The driver walks the source, sends what its filters keep and
/// places it at the destination with nothing replaced; its result carries what it sent.
pub const ImportFiles = struct { computer: ids.ComputerId, spec: api.ImportSpec };

pub const Effect = union(enum(u8)) {
    setup_computer: SetupComputer = 1,
    start_computer: StartComputer = 2,
    stop_computer: api.ComputerRef = 3,
    pause_computer: api.ComputerRef = 4,
    resume_computer: api.ComputerRef = 5,
    drop_computer: api.ComputerRef = 6,
    update_network_mode: Policy(api.SetMode) = 7,
    allow_host: Policy(api.HostChange) = 8,
    revoke_host: Policy(api.HostChange) = 9,
    attach_secret: Policy(api.Attach) = 10,
    detach_secret: Policy(api.Detach) = 11,
    delete_secret: DeleteSecret = 12,
    create_checkpoint: CreateCheckpoint = 13,
    restore_checkpoint: RestoreCheckpoint = 14,
    fork_computer: ForkComputer = 15,
    open_link: OpenLink = 16,
    // 17 named an effect that opened a link and its callback port together: the port is now
    // bound first, by `open_port`, and the link opened only once it is.
    open_port: OpenPort = 18,
    close_port: api.PortRef = 19,
    read_host: Policy(api.HostChange) = 20,
    unread_host: Policy(api.HostChange) = 21,
    change_rules: Policy(api.RulesChange) = 22,
    answer_ask: AnswerAsk = 23,
    apply_extension: Policy(ExtensionChange) = 24,
    import_files: ImportFiles = 25,
    /// A service granted: the grant's id is the policy's own number, `epoch`.
    grant_service: Policy(api.ServiceGrantChange) = 26,
    revoke_service: Policy(api.ServiceRef) = 27,
};

/// An effect under way, and the operation it belongs to.
pub const EffectRow = struct {
    id: ids.EffectId,
    op: ids.OperationId,
    effect: Effect,
};

/// The failures a driver may report. Each has its name in the protocol.
pub const DriverFailure = enum(u8) {
    failed = 1,
    disk_too_small = 2,
    unknown_checkpoint = 3,
    port_busy = 4,
    /// The failures of an import, each told as its own code.
    source_unreadable = 5,
    destination_exists = 6,
    import_too_large = 7,
    source_changed = 8,
    guest_disk_full = 9,
    nothing_to_import = 10,
    /// The checkpoint a drop takes first cannot be taken: the computer's disk is full, damaged or
    /// gone. The drop goes on without it (`State` keeps no save of it any more). A log written
    /// before this failure had its name says `failed` or `disk_too_small`, and there the drop ended.
    cannot_save = 11,
    /// The computer holds as many checkpoints, or as many disks its restores put away, as one can.
    checkpoints_full = 12,

    pub fn code(f: DriverFailure) api.ErrorCode {
        return switch (f) {
            .failed => .driver_failed,
            .disk_too_small => .disk_too_small,
            .unknown_checkpoint => .unknown_checkpoint,
            .port_busy => .port_busy,
            .source_unreadable => .source_unreadable,
            .destination_exists => .destination_exists,
            .import_too_large => .import_too_large,
            .source_changed => .source_changed,
            .guest_disk_full => .guest_disk_full,
            .nothing_to_import => .nothing_to_import,
            .cannot_save => .driver_failed,
            .checkpoints_full => .table_full,
        };
    }
};

pub const DriverOutcome = union(enum(u8)) {
    ok: void = 1,
    failed: DriverFailure = 2,
    /// The driver gave up on its deadline and cannot tell whether the effect took place.
    gave_up: void = 3,
};

/// What a driver says about one effect. A result for an effect that is no longer under way, or
/// for another operation, changes nothing.
pub const DriverResult = struct {
    effect: ids.EffectId,
    op: ids.OperationId,
    outcome: DriverOutcome,
    /// What an import sent and left behind, done or failed; null for every other effect, and
    /// for an import whose walk did not run.
    summary: ?api.ImportSummary = null,
};
