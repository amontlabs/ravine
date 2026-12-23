//! Every limit of the core, in one place. The core's tables are built from these numbers, and
//! the checks below refuse limits that cannot work together.
//!
//! A build chooses one of two profiles (`zig build -Dlimits_profile=...`). `prod` is what ships.
//! `tiny` keeps every rule and shrinks every table, so that a short run fills them: a table
//! answers `table_full`, the ring of events wraps, sessions are evicted and links expire within
//! a few inputs.

const std = @import("std");
const api = @import("../protocol/api.zig");

/// The numbers a profile chooses. Every other limit is the same in both, or made from these.
const Sizes = struct {
    sessions: comptime_int,
    computers: comptime_int,
    secrets: comptime_int,
    secret_attachments: comptime_int,
    links: comptime_int,
    links_per_computer: comptime_int,
    ports: comptime_int,
    ports_per_computer: comptime_int,
    operations: comptime_int,
    events: comptime_int,
    link_expiries_per_tick: comptime_int,
    failed_checkpoints: comptime_int,
    read_events_max: comptime_int,
    link_ttl_ns: comptime_int,
    rules: comptime_int,
    ask_lines: comptime_int,
    ask_lines_per_computer: comptime_int,
    extension_items: comptime_int,
    extension_installs: comptime_int,
    listeners: comptime_int,
    listeners_per_computer: comptime_int,
    port_grants: comptime_int,
    port_grants_per_computer: comptime_int,
};

const sizes: Sizes = switch (api.limits_profile) {
    .prod => .{
        .sessions = 64,
        .computers = 32,
        .secrets = 128,
        .secret_attachments = 256,
        .links = 64,
        .links_per_computer = 8,
        .ports = 128,
        .ports_per_computer = 8,
        .operations = 128,
        .events = 4096,
        .link_expiries_per_tick = 32,
        .failed_checkpoints = 64,
        .read_events_max = 128,
        .link_ttl_ns = 10 * 60 * 1_000_000_000,
        // Every computer's whole share at once: `computers` times `rules_per_computer`.
        .rules = 2048,
        .ask_lines = 160,
        .ask_lines_per_computer = 5,
        .extension_items = 32,
        .extension_installs = 256,
        .listeners = 1024,
        .listeners_per_computer = 32,
        .port_grants = 256,
        .port_grants_per_computer = 8,
    },
    .tiny => .{
        .sessions = 4,
        .computers = 3,
        .secrets = 4,
        .secret_attachments = 6,
        .links = 4,
        .links_per_computer = 3,
        .ports = 4,
        .ports_per_computer = 3,
        .operations = 6,
        .events = 36,
        .link_expiries_per_tick = 2,
        .failed_checkpoints = 3,
        .read_events_max = 18,
        .link_ttl_ns = 60 * 1_000_000_000,
        .rules = 4,
        .ask_lines = 6,
        .ask_lines_per_computer = 2,
        .extension_items = 4,
        .extension_installs = 4,
        .listeners = 6,
        .listeners_per_computer = 2,
        .port_grants = 6,
        .port_grants_per_computer = 2,
    },
};

pub const sessions: comptime_int = sizes.sessions;
pub const computers: comptime_int = sizes.computers;
/// The protocol's own bound: a computer's row travels with its hosts.
pub const allowed_hosts_per_computer = 64;
/// Hosts whose traffic is read, per computer: as many as may be allowed.
pub const read_hosts_per_computer = allowed_hosts_per_computer;
/// Rules of every computer together, and of one computer at most (`allow-hold-or-deny`).
pub const rules: comptime_int = sizes.rules;
pub const rules_per_computer = api.rules_per_computer;
/// Lines of every computer's open ask together: one per request held by its fingerprint.
pub const ask_lines: comptime_int = sizes.ask_lines;
/// Lines of one computer's ask at most: a burst in one computer never takes the lines of
/// another. Past it, the computer's oldest line not answered makes room.
pub const ask_lines_per_computer: comptime_int = sizes.ask_lines_per_computer;
/// How long the first copy of a request waits before its line is shown, so that a burst of
/// copies shows as one line (`asks-for-a-burst`).
pub const ask_gather_ns: u64 = 2 * 1_000_000_000;
/// How long a line not answered stays open for the same request sent again: past it, the next
/// copy opens a new line.
pub const ask_rejoin_ns: u64 = 120 * 1_000_000_000;
/// How long after its request was held an Allow once is taken for one no request used, whose line can
/// make room for a new one: longer than a hold lasts (90 s) with the time the request it lets go then
/// takes to reach its host.
pub const ask_yes_unused_ns: u64 = 120 * 1_000_000_000;
/// The most things one extension's install or enable adds to a computer: hosts allowed, hosts
/// read and rules, together. Each is staged as an input of its own before the change is asked
/// for, and taken in at once when it is done (`importing-an-extension`).
pub const extension_items: comptime_int = sizes.extension_items;
/// The rows of extensions installed on computers, every computer together.
pub const extension_installs: comptime_int = sizes.extension_installs;
pub const secrets: comptime_int = sizes.secrets;
pub const secret_attachments: comptime_int = sizes.secret_attachments;
/// The secrets attached to one computer at most: what the lease of its helper holds. A call past it
/// is refused before it reaches the log (`core.attachPastShare`).
pub const secrets_per_computer = 32;
pub const links: comptime_int = sizes.links;
pub const ports: comptime_int = sizes.ports;
/// The most links one computer has pending, and ports it holds: a computer that stops cancels
/// and closes all of them in the one input that stops it.
pub const links_per_computer: comptime_int = sizes.links_per_computer;
pub const ports_per_computer: comptime_int = sizes.ports_per_computer;
/// The listeners the computers report, every computer together, and of one computer at most: a
/// report with more keeps the lowest ports. Past the table, a report keeps what room is left.
pub const listeners: comptime_int = sizes.listeners;
pub const listeners_per_computer: comptime_int = sizes.listeners_per_computer;
/// The ranges of ports pre-granted, every computer together, and of one computer at most.
pub const port_grants: comptime_int = sizes.port_grants;
pub const port_grants_per_computer: comptime_int = sizes.port_grants_per_computer;
/// Operations under way. Each holds the one effect it issued, so there are as many effects.
pub const operations: comptime_int = sizes.operations;
/// The ring of recent events.
pub const events: comptime_int = sizes.events;

/// The most links one tick of the clock expires. When more are due, the core asks for the
/// clock again at once.
pub const link_expiries_per_tick: comptime_int = sizes.link_expiries_per_tick;
/// The events of the inputs that put out the most, each at its worst. One input's events
/// always fit in one `events` message.
pub const events_worst = struct {
    /// A tick of the clock, loop by loop: the links it expires, one event each; the binds and
    /// closes it ends whose wait passed and that are no longer wanted, at most four events each
    /// (the bind's link expired, its port closed or its close started, and its end); and the
    /// one-shot ports it closes, two events each (the port closing, its close started), no more
    /// than the effects one tick puts out. Effects asked again tell nothing.
    /// The lines of asks it shows share the links' count.
    pub const tick = link_expiries_per_tick + 4 * waits_ended_per_tick + 2 * tick_effects_max;
    /// A `secrets.add`: the secret and each of its hosts, and its operation.
    pub const secret_added = 2 + api.secret_hosts_max;
    /// The end of a run, as the end of the operation that held its computer, or its helper's
    /// exit: the computer's state, the checkpoint it is at, its helper generation, the
    /// operation's end, its listeners cleared; each of its links cancelled and each line of its
    /// ask let go; and each of its ports, an open one closed, or one whose close waited ended
    /// with that close, two events.
    pub const run_ended = 5 + links_per_computer + ask_lines_per_computer + 2 * ports_per_computer;
    /// A stop or a restore asked: the computer's state and the operation; each of its links
    /// cancelled and each line of its ask let go; and each of its ports, an open one closing
    /// with its close started, or one whose close waited ended with that close, two events.
    pub const run_ending = 2 + links_per_computer + ask_lines_per_computer + 2 * ports_per_computer;
    /// A `ports.revoke`: the range, and each port it closes, closing with its close started.
    pub const grant_revoked = 1 + 2 * ports_per_computer;
    /// A `secrets.delete`: each attachment of the secret, at most one per computer, and its
    /// operation.
    pub const secret_deleted = 1 + computers;
    /// An extension's change: once done, each thing it adds or takes out, its row, the
    /// computer's confirmed number and the operation's end; or, a disable in force from its
    /// call on, each rule it takes out, the rule an answer's widening it carries in, its row,
    /// the computer's numbers and its operation.
    pub const extension_changed = 4 + extension_items;
    /// An `extensions.remove`: the extension's row on each computer.
    pub const extension_removed = computers;
    /// The end of an import, or of the start that leads a setup's copy-in to it, whose helper
    /// exited meanwhile: the end of its run as `run_ended` has it, and the import's line
    /// (`files_imported`).
    pub const import_ended = run_ended + 1;
};
/// The most events one input can put out: the worst of `events_worst`.
pub const events_per_input_max = @max(
    @max(@max(events_worst.tick, events_worst.secret_added), @max(events_worst.run_ended, events_worst.secret_deleted)),
    @max(@max(events_worst.extension_changed, events_worst.extension_removed), @max(events_worst.import_ended, @max(events_worst.run_ending, events_worst.grant_revoked))),
);
/// Checkpoints whose creation failed, kept so a restore or a fork of one is refused.
pub const failed_checkpoints: comptime_int = sizes.failed_checkpoints;
/// The most effects one input can put out: a stop or a restore and the close of each open port of
/// its computer. Pre-granted listeners are opened at the end of an input with what is left of
/// it (`realised_events`).
pub const effects_per_input_max = 1 + ports_per_computer;
/// The most effects one tick of the clock puts out: it asks again for what waited, and closes
/// ports whose time passed, up to this many.
pub const tick_effects_max = 2;
/// The events of one pre-granted listener opened: its port, and the operation that opens it.
pub const realised_events = 2;
/// The most binds and closes one tick of the clock ends because their wait passed and they are
/// no longer wanted. When more are due, the core asks for the clock again at once.
pub const waits_ended_per_tick = 1;
/// The most times a failed bind is asked again, and the wait before the first new try of any
/// effect, which doubles at each one. A narrowing or a deletion is asked until it holds.
pub const retries_max = 6;
pub const retry_first_ns: u64 = 1_000_000_000;
/// The longest wait before a narrowing or a deletion is asked again: they are asked until they
/// hold, never given up.
pub const retry_wait_max_ns: u64 = 30_000_000_000;
/// The most failed policy changes kept of one computer by number; past them, the lowest and the
/// highest of those let go are kept.
pub const policy_failures_kept: comptime_int = 4;
/// The most computers that may hold one secret's value: each, at most once.
pub const holders: comptime_int = secrets * computers;
/// The most events one read of the ring hands out.
pub const read_events_max: comptime_int = sizes.read_events_max;

/// How long a link waits for your answer, in awake time.
pub const link_ttl_ns: u64 = sizes.link_ttl_ns;
/// The first host port given to a port; ports take the first free one from here, starting just
/// past the last one your Mac refused as busy (`State.host_port_from`). The given ports end below
/// 49152, where macOS hands out ports of its own to any program's outgoing connection.
pub const host_port_first: u16 = 20000;
/// How many host ports a forward or a preview may be given, from `host_port_first` on: one for
/// each row of the table, and one more for each service any computer may be granted, since a
/// port granted as a service is never given (`host-service-channel`). There is a free one
/// whenever the table has room.
pub const host_ports: comptime_int = ports + computers * api.services_max;
/// The first host port given by v11 / protocol v8 engines (`[49152, 49152 + ports)`). Kept so
/// saved v11 states and v8 snapshots carrying active forwards remain valid across upgrade.
pub const legacy_host_port_first: u16 = 49152;

/// The size of one slot of the engine's log. One input fills one slot.
pub const log_slot_size = 4096;

comptime {
    if (@FieldType(api.ComputerRow, "hosts").capacity != allowed_hosts_per_computer) {
        @compileError("the protocol's host list and the core's limit differ");
    }
    if (@FieldType(api.ComputerRow, "read_hosts").capacity != read_hosts_per_computer) {
        @compileError("the protocol's read host list and the core's limit differ");
    }
    if (events < 2 * events_per_input_max) @compileError("the ring must hold two inputs' events");
    if (events_per_input_max > api.events_per_message_max) @compileError("one input's events must fit in one message");
    if (events_per_input_max < 2 + api.secret_hosts_max) @compileError("a secret and its hosts must fit in one input");
    if (read_events_max < events_per_input_max) @compileError("a read must hold one whole input");
    for (.{ events_worst.tick, events_worst.secret_added, events_worst.run_ended, events_worst.secret_deleted, events_worst.extension_changed, events_worst.extension_removed, events_worst.import_ended, events_worst.run_ending, events_worst.grant_revoked }) |worst| {
        if (events_per_input_max < worst) @compileError("an input's events at their worst must fit in one input");
    }
    if (links_per_computer > links or ports_per_computer > ports) @compileError("a computer cannot hold more than the table");
    if (listeners_per_computer > listeners or port_grants_per_computer > port_grants) @compileError("a computer cannot hold more than the table");
    if (listeners_per_computer > api.listeners_per_computer_max) @compileError("a computer's listeners must fit `listeners_changed`");
    if (listeners > @FieldType(api.PortList, "listeners").capacity) @compileError("`ports.list` cannot hold every listener");
    if (port_grants > @FieldType(api.PortList, "grants").capacity) @compileError("`ports.list` cannot hold every pre-grant");
    if (tick_effects_max > effects_per_input_max) @compileError("a tick cannot put out more effects than an input");
    // A stop's closes are started in the input that asks it: the table holds them with it.
    if (operations < effects_per_input_max) @compileError("the operations table must hold a stop and its closes");
    if (ask_lines > api.ask_lines_max) @compileError("`network.list_asks` cannot hold every line");
    // Every line at its longest fits in one frame: `network.list_asks` answers with all of them.
    if (api.maxEncodedSize(api.AskList) > api.body_size_max) @compileError("`network.list_asks` with every line cannot fit in one frame");
    // Every computer's share fits at once: no computers together ever take another's lines.
    if (ask_lines < computers * ask_lines_per_computer) @compileError("every computer's share of ask lines must fit the table at once");
    // The same for listeners and pre-grants: computers that fill their share never take
    // another's.
    if (listeners < computers * listeners_per_computer) @compileError("every computer's share of listeners must fit the table at once");
    if (port_grants < computers * port_grants_per_computer) @compileError("every computer's share of pre-grants must fit the table at once");
    if (read_events_max > events) @compileError("a read cannot hold more than the ring");
    if (@as(u32, host_port_first) + host_ports > legacy_host_port_first) @compileError("the given host ports must end below macOS's ephemeral ports");
    if (@as(u32, legacy_host_port_first) + ports > std.math.maxInt(u16) + 1) @compileError("the legacy host port range must fit in u16");
    if (@as(u32, host_port_first) < @as(u32, legacy_host_port_first) + ports and @as(u32, legacy_host_port_first) < @as(u32, host_port_first) + host_ports) {
        @compileError("the current and legacy host port ranges must be disjoint");
    }
    if (secret_attachments < secrets) @compileError("every secret needs room for one attachment");
    // A read answers with every row of these tables in one message.
    if (computers > @FieldType(api.ComputerList, "rows").capacity) @compileError("`computers.list` cannot hold every computer");
    if (computers > @FieldType(api.SecretSummary, "attached_computers").capacity) @compileError("a secret's row cannot hold every computer");
    if (ports > @FieldType(api.PortList, "rows").capacity) @compileError("`ports.list` cannot hold every port");
    // An extension's rules all fit one computer's share, and its change one log slot's parts.
    if (extension_items > rules_per_computer or extension_items > std.math.maxInt(u16)) @compileError("an extension's things cannot all fit one computer");
    // Every computer's whole share of rules fits the table at once: no computers together ever
    // take another's. The tiny profile keeps its table smaller than one share, so that it fills.
    if (api.limits_profile == .prod and rules < computers * rules_per_computer) @compileError("every computer's share of rules must fit the table at once");
    if (extension_installs < computers) @compileError("every computer needs room for one installed extension");
    if (sessions == 0 or computers == 0 or secrets == 0 or links == 0 or ports == 0 or operations == 0) {
        @compileError("a table with no row can hold nothing");
    }
}
