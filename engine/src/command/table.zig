//! Every group, action, argument and flag of the `ravine` command, in one table (`ravine-command`,
//! `mvp-api-v2`). The parser reads the command line against it, `--help` prints it, and `--llms`
//! and `--schema` describe it as JSON, so none of them can say what the others do not. Its
//! groups and actions are the protocol's: each call of `api.MutationCall` and `api.ReadCall` is
//! an action here and each action is a call, or `engine follow`, which has messages of its own;
//! the compiler checks both ways, and `calls.zig` builds each call from its parameters, field by
//! field, by name.

const std = @import("std");
const engine = @import("engine");

const api = engine.api;
const input = engine.core.input;
const Projection = engine.core.projection.Projection;

/// Each action, named `<group>_<action>` as the protocol names it.
pub const Action = enum {
    engine_status,
    engine_snapshot,
    engine_follow,
    engine_stop,
    computers_setup,
    computers_list,
    computers_get,
    computers_start,
    computers_stop,
    computers_pause,
    computers_resume,
    computers_drop,
    computers_ssh_info,
    computers_import,
    network_set_mode,
    network_allow_host,
    network_revoke_host,
    network_read_host,
    network_unread_host,
    network_list_hosts,
    network_add_rule,
    network_remove_rule,
    network_ask_unlisted,
    network_answer_ask,
    network_dismiss_ask,
    network_grant_service,
    network_revoke_service,
    network_list_rules,
    network_list_asks,
    secrets_add,
    secrets_list,
    secrets_attach,
    secrets_detach,
    secrets_delete,
    checkpoints_create,
    checkpoints_list,
    checkpoints_restore,
    checkpoints_fork,
    checkpoints_diff,
    links_list_pending,
    links_approve,
    links_deny,
    ports_list,
    ports_open,
    ports_close,
    ports_grant,
    ports_revoke,
    record_query,
    record_head,
    record_verify,
    record_opinions,
    receipts_list,
    receipts_get,
    receipts_export,
    extensions_list,
    extensions_inspect,
    extensions_import,
    extensions_install,
    extensions_disable,
    extensions_enable,
    extensions_remove,
    panels_list,
    panels_show,
};

/// The kinds of id the engine hands out, which an argument can name.
pub const Id = enum { computer, secret, checkpoint, link, port, receipt };

pub const Range = struct { min: u64, max: u64 };

/// What an argument or a flag takes.
pub const Value = union(enum) {
    /// An id the engine gave: a whole number from 1.
    id: Id,
    /// Text of at least one byte and at most this many.
    text: u16,
    /// One of these words.
    choice: []const []const u8,
    /// A whole number in this range.
    number: Range,
    /// A time, in RFC 3339: `2026-11-30T09:00:00Z`, with a fraction of a second or an offset
    /// if you like.
    time,
    /// A path on your Mac, of at most 1024 bytes. A relative one is taken from the current
    /// directory.
    path,
    /// An open file descriptor of the process, by its number.
    fd,
    /// Nothing: the flag is on when it is given.
    on,
};

/// An argument, in its place on the command line, or a flag, `--name`.
pub const Param = struct {
    name: []const u8,
    value: Value,
    flag: bool,
    required: bool,
    /// How many times it may be given. More than once makes it a list.
    most: u8 = 1,
    /// What a flag stands for when it is not given.
    default: ?[]const u8 = null,
    /// What a text must be beyond its length, as the engine's validation takes it.
    rule: TextRule = .any,
    about: []const u8,
};

/// What a text must be beyond its length, as the engine's validation takes it
/// (`core/input.zig`). The parser holds a text to its rule, so the command refuses it, with the
/// name the engine would, before it connects to the engine and before it asks for a secret's
/// value.
pub const TextRule = enum {
    any,
    computer_name,
    secret_name,
    env_var,
    label,
    host,
    guest_path,

    pub fn valid(r: TextRule, t: []const u8) bool {
        return switch (r) {
            .any => true,
            .computer_name => input.validComputerName(t),
            .secret_name => input.validSecretName(t),
            .env_var => input.validEnvVar(t),
            .label => input.validLabel(t),
            .host => input.validHost(t),
            .guest_path => input.validGuestPath(t),
        };
    }

    /// The JSON Schema `pattern` that says the same, when a pattern can: a host is a name or a
    /// public address, which none says whole.
    pub fn pattern(r: TextRule) ?[]const u8 {
        return switch (r) {
            .any, .host, .guest_path => null,
            .computer_name => computer_name_pattern,
            .secret_name => secret_name_pattern,
            .env_var => env_var_pattern,
            .label => label_pattern,
        };
    }

    /// The name the engine refuses a text with when it breaks the rule, or is empty or too long:
    /// `invalid_host` for a host, `invalid_input` for any other.
    pub fn refusal(r: TextRule) api.ErrorCode {
        return switch (r) {
            .host => .invalid_host,
            .any, .computer_name, .secret_name, .env_var, .label, .guest_path => .invalid_input,
        };
    }

    /// What the rule takes, in a sentence, or null when the text's length says it all.
    pub fn about(r: TextRule) ?[]const u8 {
        return switch (r) {
            .any => null,
            .computer_name => "Lowercase letters, digits and -, starting with a letter.",
            .secret_name => "Letters, digits, _, - and .",
            .env_var => "Uppercase letters, digits and _, not starting with a digit.",
            .label => "Printable ASCII.",
            .host => "A lowercase host name, such as pypi.org: never this Mac, a bare IP address, a single-label name, or a local or internal name.",
            .guest_path => "A path in the computer's home, such as app or code/app: no empty, . or .. name, none starting with -, and not under .ravine.",
        };
    }
};

/// What an action prints, with `--json` as one JSON object per line.
pub const Shape = enum {
    /// One line: the engine's answer.
    one,
    /// One line for each row of the answer, in its order, every page of it.
    rows,
    /// One line: what the engine accepted of the call.
    accepted,
    /// The record's own lines, as the engine stores them: already one JSON object per line.
    record,
    /// The whole state, then each event as it happens, and the whole state again after a
    /// `resync`.
    follow,
    /// The export's own bytes; with `--json`, one line that holds them.
    export_text,
    /// One line for each panel, as the engine lists them.
    panel_list,
    /// What the engine accepted; then, when there is an import, its line once it ended.
    imported,
    /// What a panel shows, as the engine folded it: its widgets as text; with `--json`, one line
    /// that holds the engine's JSON as it wrote it.
    panel,
};

pub const Spec = struct {
    action: Action,
    /// The kind of the action, as `mvp-api-v2` names it.
    kind: []const u8,
    about: []const u8,
    params: []const Param = &.{},
    /// Sets of parameters of which exactly one is given whole, and nothing of the others.
    forms: []const []const []const u8 = &.{},
    /// Parameters of which at most one is given.
    exclusive: []const []const u8 = &.{},
    /// A word of a choice that needs another parameter given.
    needs: []const Needs = &.{},
    shape: Shape,
    /// The engine's refusals this action is most likely to meet, as `mvp-api-v2` lists them. Any
    /// call can also meet the refusals every call shares.
    refusals: []const api.ErrorCode = &.{},
    /// What a person reads when rows, lines or facts printed as text are none.
    empty: []const u8 = "",
    /// The `bool` field of the answer that says the check passed: the command exits with 1
    /// when it is false.
    passes: ?[]const u8 = null,
    /// Whether the action takes a secret's value: no word given to it is ever repeated, since one
    /// may be the value typed in the wrong place.
    takes_secret: bool = false,
};

/// A word of a choice that needs another parameter given: `--format bundle` needs `--dest-path`.
/// The parser holds a command line to it, and the action's schema says it.
pub const Needs = struct {
    choice: []const u8,
    word: []const u8,
    needs: []const u8,
    /// Why, in a few words.
    why: []const u8,
};

fn arg(name: []const u8, value: Value, about: []const u8) Param {
    return .{ .name = name, .value = value, .flag = false, .required = true, .about = about };
}

fn textArg(name: []const u8, max: u16, rule: TextRule, about: []const u8) Param {
    return .{ .name = name, .value = .{ .text = max }, .flag = false, .required = true, .rule = rule, .about = about };
}

/// The characters each kind of name takes, as the engine's validation takes them
/// (`core/input.zig`): a test holds each to it.
pub const computer_name_pattern = "^[a-z][a-z0-9-]*$";
pub const secret_name_pattern = "^[A-Za-z0-9_.-]+$";
pub const env_var_pattern = "^[A-Z_][A-Z0-9_]*$";
pub const label_pattern = "^[ -~]+$";

fn optionalArg(name: []const u8, value: Value, about: []const u8) Param {
    return .{ .name = name, .value = value, .flag = false, .required = false, .about = about };
}

fn flag(name: []const u8, value: Value, about: []const u8) Param {
    return .{ .name = name, .value = value, .flag = true, .required = false, .about = about };
}

fn flagOr(name: []const u8, value: Value, default: []const u8, about: []const u8) Param {
    return .{ .name = name, .value = value, .flag = true, .required = false, .default = default, .about = about };
}

fn list(name: []const u8, value: Value, required: bool, most: u8, about: []const u8) Param {
    return .{ .name = name, .value = value, .flag = true, .required = required, .most = most, .about = about };
}

fn on(name: []const u8, about: []const u8) Param {
    return .{ .name = name, .value = .on, .flag = true, .required = false, .about = about };
}

/// The words of an enum of the protocol, in its order.
pub fn words(comptime E: type) []const []const u8 {
    comptime {
        const names = std.meta.fieldNames(E);
        var out: [names.len][]const u8 = undefined;
        for (names, 0..) |n, i| out[i] = n;
        const final = out;
        return &final;
    }
}

const computer = arg("computer", .{ .id = .computer }, "The computer's id.");
const name_max = api.ComputerName.capacity;
const recipe_name_max = @import("recipes").store.name_max;

/// The computer whose record is read; without it, the engine's own record, which holds every
/// event.
const record_computer = optionalArg("computer", .{ .id = .computer }, "The computer whose record is read. Without it: the engine's own record, which holds every event.");

/// The receipt `receipts get` and `receipts export` name: by its id, or as the span between two
/// checkpoints of a computer.
const receipt_target = [_]Param{
    optionalArg("receipt", .{ .id = .receipt }, "The receipt's id: the id of the checkpoint it ends at."),
    flag("computer", .{ .id = .computer }, "The computer, for a receipt between two checkpoints: the one it ends at is of this computer."),
    flag("from", .{ .id = .checkpoint }, "The checkpoint the receipt starts from: one of the computer's, or one of a computer it was forked from, at or before the checkpoint of the fork."),
    flag("to", .{ .id = .checkpoint }, "The checkpoint of the computer the receipt ends at."),
};
const receipt_forms: []const []const []const u8 = &.{ &.{"receipt"}, &.{ "computer", "from", "to" } };

/// How an import is made, for `computers import` and `computers setup --import`.
const import_flags = [_]Param{
    .{ .name = "to", .value = .{ .text = api.GuestPath.capacity }, .flag = true, .required = false, .rule = .guest_path, .about = "Where the copy lands, relative to the computer's home. Without it: the last name of the path, in the home." },
    on("include_ignored", "Sends Git-ignored files too. Without it they stay on your Mac."),
    on("include_env", "Sends env files too: .env, .env.* and .envrc. Without it they stay on your Mac."),
    on("https_remotes", "Rewrites the copied repositories' SSH Git remotes to HTTPS, which the computer can reach without a key."),
};

fn host(about: []const u8) Param {
    return .{ .name = "host", .value = .{ .text = api.Host.capacity }, .flag = false, .required = true, .rule = .host, .about = about };
}

/// Every refusal a call can meet, whatever its action (`mvp-api-v2`).
pub const shared_refusals = [_]api.ErrorCode{
    .engine_unreachable, .version_unsupported, .unauthenticated, .invalid_input, .session_evicted,
    .number_too_low,     .content_differs,     .source_full,     .table_full,    .record_behind,
    .outcome_unknown,    .not_allowed,
};

pub const specs = [_]Spec{
    // engine
    .{
        .action = .engine_status,
        .kind = "read",
        .about = "Prints the engine's protocol version, its history, its last event, how far its recorder has written, and how many computers it holds.",
        .shape = .one,
    },
    .{
        .action = .engine_snapshot,
        .kind = "read",
        .about = "Prints the whole state the engine holds at its last event: computers, secrets by name, attachments, links, ports and operations under way.",
        .shape = .one,
    },
    .{
        .action = .engine_follow,
        .kind = "stream",
        .about = "Prints the whole state, then each event as it happens, until you press Ctrl-C or the time given runs out. When events are missed, it says `resync` and prints the whole state again.",
        .params = &.{flag("timeout_ms", .{ .number = .{ .min = 1, .max = std.math.maxInt(u32) } }, "Stops after this many milliseconds.")},
        .shape = .follow,
        .refusals = &.{.version_unsupported},
    },
    .{
        .action = .engine_stop,
        .kind = "protective / control",
        .about = "Stops the engine cleanly when no computer is active and no operation is under way. Pass --force to stop the engine while computers keep running in their helpers.",
        .params = &.{on("force", "Stops the engine even when computers are active or operations are under way; running computers keep running in their helpers.")},
        .shape = .one,
        .refusals = &.{ .computer_running, .operation_under_way, .version_unsupported },
    },
    // computers
    .{
        .action = .computers_setup,
        .kind = "granting",
        .about = "Sets up a new computer with this name and network mode. With --recipe, makes it from a registered recipe: the recipe is checked, its disk is built once on the computer's host in a computer with no secret, the new computer gets a copy with an identity of its own, the hosts the recipe allows are allowed, and the secrets it needs are named. With --import, then starts it and copies a file or folder of your Mac into it once, waits for the copy, and prints what your Mac sent and left behind.",
        .params = &([_]Param{
            textArg("name", name_max, .computer_name, "The computer's name: lowercase letters, digits and -, starting with a letter."),
            arg("network_mode", .{ .choice = words(api.NetworkMode) }, "What the computer's network reaches: every host, the hosts you allow, or none."),
            flag("recipe", .{ .text = recipe_name_max }, "A recipe registered with ravine recipe add, which the computer is made from. Without it: a blank computer of the base system."),
            flag("import", .path, "A file or folder of your Mac to copy into the computer once it runs. Nothing stays shared: later changes on either side stay there."),
        } ++ import_flags),
        .exclusive = &.{ "recipe", "import" },
        .shape = .imported,
        .refusals = &.{ .invalid_input, .disk_too_small, .table_full, .source_unreadable, .destination_exists, .import_too_large, .source_changed, .guest_disk_full, .nothing_to_import },
    },
    .{ .action = .computers_list, .kind = "read", .about = "Lists the computers.", .shape = .rows, .empty = "No computer is set up." },
    .{ .action = .computers_get, .kind = "read", .about = "Prints one computer, with the ports of your Mac it is granted.", .params = &.{computer}, .shape = .one, .refusals = &.{.unknown_computer} },
    .{ .action = .computers_start, .kind = "protective / control", .about = "Starts a computer.", .params = &.{computer}, .shape = .accepted, .refusals = &.{ .unknown_computer, .invalid_state, .operation_under_way } },
    .{ .action = .computers_stop, .kind = "protective / control", .about = "Stops a computer: every program running in it ends.", .params = &.{computer}, .shape = .accepted, .refusals = &.{ .unknown_computer, .invalid_state, .operation_under_way } },
    .{ .action = .computers_pause, .kind = "protective / control", .about = "Pauses a computer: its programs are frozen where they are until you resume it.", .params = &.{computer}, .shape = .accepted, .refusals = &.{ .unknown_computer, .invalid_state, .operation_under_way } },
    .{ .action = .computers_resume, .kind = "protective / control", .about = "Resumes a paused computer.", .params = &.{computer}, .shape = .accepted, .refusals = &.{ .unknown_computer, .invalid_state, .operation_under_way } },
    .{ .action = .computers_drop, .kind = "destructive", .about = "Drops a computer.", .params = &.{computer}, .shape = .accepted, .refusals = &.{ .unknown_computer, .computer_running } },
    .{ .action = .computers_ssh_info, .kind = "read", .about = "Prints how to reach a computer over SSH.", .params = &.{computer}, .shape = .one, .refusals = &.{.unknown_computer} },
    .{
        .action = .computers_import,
        .kind = "granting",
        .about = "Copies a file or folder of your Mac into a running computer, once, waits for the copy, and prints what your Mac sent and left behind. Nothing stays shared, and nothing in the computer is replaced.",
        .params = &([_]Param{
            computer,
            arg("path", .path, "The file or folder on your Mac."),
        } ++ import_flags),
        .shape = .imported,
        .refusals = &.{ .unknown_computer, .invalid_state, .operation_under_way, .source_unreadable, .destination_exists, .import_too_large, .source_changed, .guest_disk_full, .nothing_to_import },
    },
    // network
    .{
        .action = .network_set_mode,
        .kind = "granting (widening) / protective (narrowing)",
        .about = "Sets what a computer's network reaches: every host, the hosts you allow, or none.",
        .params = &.{ computer, arg("mode", .{ .choice = words(api.NetworkMode) }, "The network mode.") },
        .shape = .accepted,
        .refusals = &.{ .unknown_computer, .invalid_input },
    },
    .{
        .action = .network_allow_host,
        .kind = "granting",
        .about = "Adds a host to those a computer may reach when its network is limited.",
        .params = &.{ computer, host("A host name, such as pypi.org.") },
        .shape = .accepted,
        .refusals = &.{ .unknown_computer, .invalid_host },
    },
    .{
        .action = .network_revoke_host,
        .kind = "protective",
        .about = "Takes a host off those a computer may reach.",
        .params = &.{ computer, host("A host name, such as pypi.org.") },
        .shape = .accepted,
        .refusals = &.{ .unknown_computer, .invalid_host },
    },
    .{
        .action = .network_read_host,
        .kind = "granting",
        .about = "Has Ravine read a host's encrypted traffic for a computer, in every network mode: the record shows what was sent, and a secret attached for the host is put in place of its placeholder. Reading does not allow the host when the network is limited.",
        .params = &.{ computer, host("A host name, such as api.anthropic.com.") },
        .shape = .accepted,
        .refusals = &.{ .unknown_computer, .invalid_host },
    },
    .{
        .action = .network_unread_host,
        .kind = "protective",
        .about = "Stops Ravine reading a host's encrypted traffic for a computer: the traffic passes encrypted, and no secret is put in place for the host.",
        .params = &.{ computer, host("A host name, such as api.anthropic.com.") },
        .shape = .accepted,
        .refusals = &.{ .unknown_computer, .invalid_host },
    },
    .{
        .action = .network_list_hosts,
        .kind = "read",
        .about = "Lists the hosts a computer may reach, the hosts whose traffic Ravine reads, the hosts it reached, the hosts it was denied, and the ports of your Mac it is granted (network grant-service), each with its label and grant id.",
        .params = &.{computer},
        .shape = .one,
        .refusals = &.{.unknown_computer},
    },
    .{
        .action = .network_add_rule,
        .kind = "granting (allow) / protective (hold, deny)",
        .about = "Adds a rule to a computer: it allows a host, holds its requests for your answer, or denies them, in every network mode. A rule that holds or denies wins over one that allows; with --method or --path it names only the requests Ravine reads that match. With --tool it matches instead the tools a limited computer's model call to the host turns on that the provider runs: a call goes on only when such rules allow every one of its tools. With --service in place of the host, it decides the calls to a port of your Mac that the computer is granted (network grant-service), which no rule on a host decides. Then --field with --equals, --prefix or --suffix also matches one key of the call's JSON body, such as model: an allow rule matches only a body that shows that key as one text matching a value, and a hold or deny rule matches unless the body shows that key as one text of up to 64 visible ASCII characters matching none, in capitals or small letters. An allow rule that names only --service lets every call to that port through, and prints a warning.",
        .params = &.{
            computer,
            textArg("id", api.RuleId.capacity, .any, "The rule's id: letters, digits, -, _ and ., not starting with ask-, which names the rules your answers to asks add."),
            arg("action", .{ .choice = words(api.RuleAction) }, "What the rule does."),
            .{ .name = "host", .value = .{ .text = api.Host.capacity }, .flag = false, .required = false, .rule = .host, .about = "A host name, such as pypi.org." },
            flag("service", .{ .number = .{ .min = 1, .max = std.math.maxInt(u16) } }, "A port of your Mac's loopback the computer is granted, from 1024, in place of the host."),
            flag("method", .{ .text = api.RuleMethod.capacity }, "Only requests of this method, in capital letters, such as POST."),
            flag("path", .{ .text = api.RulePath.capacity }, "Only requests whose path starts with this, such as /v1/: the part before the ?, with no space, ;, escaped slash, or . or .. segment."),
            flag("field", .{ .text = api.FieldKey.capacity }, "For a service: the top-level key of the JSON body to match, such as model. It needs one of --equals, --prefix and --suffix."),
            list("equals", .{ .text = api.FieldValue.capacity }, false, api.field_values_max, "The field's whole value is this one, or another of those given."),
            list("prefix", .{ .text = api.FieldValue.capacity }, false, api.field_values_max, "The field's value starts with this one, or another of those given, such as llama3:."),
            list("suffix", .{ .text = api.FieldValue.capacity }, false, api.field_values_max, "The field's value ends with this one, or another of those given, such as -cloud."),
            flag("reason", .{ .text = api.RuleReason.capacity }, "Why: a refusal says it to the program."),
            flagOr("tool", .{ .choice = words(std.meta.Tag(api.ToolMatch)) }, "none", "The tools the provider runs it matches: any, those whose kind equals --tool-kind, or those whose kind starts with it, such as web_fetch_. none: it matches requests."),
            flag("tool_kind", .{ .text = api.ToolKind.capacity }, "The kind --tool equals or starts with, such as web_search_ or googleSearch."),
        },
        .forms = &.{ &.{"host"}, &.{"service"} },
        .exclusive = &.{ "equals", "prefix", "suffix" },
        .needs = &.{
            .{ .choice = "tool", .word = "equals", .needs = "tool_kind", .why = "It names the kind a tool equals" },
            .{ .choice = "tool", .word = "versioned_prefix", .needs = "tool_kind", .why = "It names the kind a tool starts with" },
        },
        .shape = .accepted,
        .refusals = &.{ .unknown_computer, .invalid_host, .invalid_input, .operation_under_way, .table_full },
    },
    .{
        .action = .network_remove_rule,
        .kind = "granting (hold, deny) / protective (allow)",
        .about = "Removes a rule of a computer.",
        .params = &.{ computer, textArg("id", api.RuleId.capacity, .any, "The rule's id.") },
        .shape = .accepted,
        .refusals = &.{ .unknown_computer, .operation_under_way, .table_full },
    },
    .{
        .action = .network_ask_unlisted,
        .kind = "granting (on) / protective (off)",
        .about = "Turns asking on unlisted hosts on or off for a limited computer: with it on, a request to a host the computer does not list waits for your answer instead of being refused.",
        .params = &.{ computer, arg("state", .{ .choice = &.{ "on", "off" } }, "on or off.") },
        .shape = .accepted,
        .refusals = &.{ .unknown_computer, .operation_under_way, .table_full },
    },
    .{
        .action = .network_answer_ask,
        .kind = "granting (allow) / protective (deny)",
        .about = "Answers a line of a computer's ask, as network list-asks prints it: allow_once lets that request through once, allow_and_add allows its host from now on (only on a line held because its host is not listed), deny refuses it, always_deny refuses its host from now on, or only the tool a tool rule held it for. A line held for a call to a service of your Mac takes only allow_once and deny.",
        .params = &.{
            computer,
            textArg("fingerprint", 64, .any, "The line's fingerprint, 64 hex digits."),
            arg("line", .{ .number = .{ .min = 1, .max = std.math.maxInt(u32) } }, "The line's number."),
            arg("action", .{ .choice = words(api.AskAction) }, "Your answer."),
            arg("revision", .{ .number = .{ .min = 0, .max = std.math.maxInt(u64) } }, "The ask's revision, as network list-asks printed it: a line that changed since is refused as expired."),
        },
        .shape = .accepted,
        .refusals = &.{ .invalid_input, .unknown_computer, .expired, .once_only, .operation_under_way, .table_full },
    },
    .{
        .action = .network_dismiss_ask,
        .kind = "protective",
        .about = "Sets aside a line of a computer's ask: it closes, and the same request sent again opens a new line. An answered line is withdrawn first, its answer sent again as a deny that uses up any yes kept for it, and closes once the helper confirms. A line whose request still waits is refused as under way.",
        .params = &.{
            computer,
            textArg("fingerprint", 64, .any, "The line's fingerprint, 64 hex digits."),
            arg("line", .{ .number = .{ .min = 1, .max = std.math.maxInt(u32) } }, "The line's number."),
        },
        .shape = .accepted,
        .refusals = &.{ .invalid_input, .unknown_computer, .expired, .operation_under_way },
    },
    .{
        .action = .network_grant_service,
        .kind = "granting",
        .about = "Lets a computer reach one port of your Mac's loopback, 127.0.0.1:<port>, through the boundary and under the computer's rules, in every network mode. Nothing else on the Mac is reachable. The name is a label you choose for what runs there, such as ollama. A fork is never granted what its source was.",
        .params = &.{
            computer,
            arg("port", .{ .number = .{ .min = 1, .max = std.math.maxInt(u16) } }, "The port on your Mac, from 1024."),
            .{ .name = "name", .value = .{ .text = api.ServiceName.capacity }, .flag = true, .required = true, .about = "A label: lowercase letters, digits and -, starting with a letter, such as ollama." },
        },
        .shape = .accepted,
        .refusals = &.{ .unknown_computer, .invalid_input, .invalid_port, .service_granted, .port_busy, .operation_under_way, .table_full },
    },
    .{
        .action = .network_revoke_service,
        .kind = "protective",
        .about = "Takes a computer's channel to a port of your Mac away: every call on it is cut.",
        .params = &.{
            computer,
            arg("port", .{ .number = .{ .min = 1, .max = std.math.maxInt(u16) } }, "The port on your Mac."),
        },
        .shape = .accepted,
        .refusals = &.{ .unknown_computer, .unknown_service, .operation_under_way, .table_full },
    },
    .{
        .action = .network_list_rules,
        .kind = "read",
        .about = "Lists a computer's rules, in the order they were added, and whether it asks on unlisted hosts.",
        .params = &.{computer},
        .shape = .one,
        .refusals = &.{.unknown_computer},
    },
    .{
        .action = .network_list_asks,
        .kind = "read",
        .about = "Lists the open lines of the asks, of every computer or of one, with the ask's revision an answer gives back.",
        .params = &.{optionalArg("computer", .{ .id = .computer }, "Only this computer's ask, with its revision.")},
        .shape = .one,
        .refusals = &.{.unknown_computer},
    },
    // secrets
    .{
        .action = .secrets_add,
        .kind = "granting (host-only)",
        .about = "Adds a secret, which Ravine sends only to the hosts given. You type its value at a prompt that does not show it, or it is read from standard input or a file descriptor: never from an argument, which other programs can read. One newline at the end of what is read is not part of the value. The value is never printed.",
        .params = &.{
            textArg("name", api.SecretName.capacity, .secret_name, "The secret's name, which agents see: letters, digits, _, - and ."),
            .{ .name = "host", .value = .{ .text = api.Host.capacity }, .flag = true, .required = true, .most = api.secret_hosts_max, .rule = .host, .about = "A host the value may be sent to." },
            on("value_stdin", "Reads the value from standard input, to its end."),
            flag("value_fd", .fd, "Reads the value from this open file descriptor, to its end."),
        },
        .exclusive = &.{ "value_stdin", "value_fd" },
        .shape = .accepted,
        .refusals = &.{ .duplicate_secret_name, .empty_hosts, .invalid_host },
        .takes_secret = true,
    },
    .{ .action = .secrets_list, .kind = "read", .about = "Lists the secrets: their names, their hosts and the computers each is attached to. Never a value.", .shape = .rows, .empty = "No secret." },
    .{
        .action = .secrets_attach,
        .kind = "granting",
        .about = "Attaches a secret to a computer, under an environment variable. The computer sees a placeholder there, never the value: Ravine puts the value in place of the placeholder on the way to the secret's hosts whose traffic it reads. Neither reading nor allowing a host is turned on unless you pass --read or --allow; what the hosts still need is said on standard error.",
        .params = &.{
            arg("secret", .{ .id = .secret }, "The secret's id."),
            computer,
            textArg("env_var", api.EnvVar.capacity, .env_var, "The environment variable that holds the placeholder: uppercase letters, digits and _, not starting with a digit."),
            on("read", "Turns reading on for each of the secret's hosts the computer does not read yet, before the secret is attached, or right after when another change of secrets is under way: Ravine puts the value in place only in traffic it reads."),
            on("allow", "Allows each of the secret's hosts a limited computer does not allow yet, before the secret is attached, or right after when another change of secrets is under way."),
        },
        .shape = .accepted,
        .refusals = &.{ .unknown_secret, .unknown_computer, .invalid_input, .table_full },
    },
    .{
        .action = .secrets_detach,
        .kind = "protective",
        .about = "Detaches a secret from a computer.",
        .params = &.{ arg("secret", .{ .id = .secret }, "The secret's id."), computer },
        .shape = .accepted,
        .refusals = &.{ .unknown_secret, .unknown_computer, .invalid_input },
    },
    .{
        .action = .secrets_delete,
        .kind = "destructive",
        .about = "Deletes a secret.",
        .params = &.{arg("secret", .{ .id = .secret }, "The secret's id.")},
        .shape = .accepted,
        .refusals = &.{.unknown_secret},
    },
    // checkpoints
    .{
        .action = .checkpoints_create,
        .kind = "protective",
        .about = "Takes a checkpoint of a computer's disk.",
        .params = &.{ computer, .{ .name = "label", .value = .{ .text = api.Label.capacity }, .flag = true, .required = false, .rule = .label, .about = "A few words that say what the checkpoint is for, in printable ASCII." } },
        .shape = .accepted,
        .refusals = &.{ .unknown_computer, .table_full, .disk_too_small },
    },
    .{ .action = .checkpoints_list, .kind = "read", .about = "Lists a computer's checkpoints, oldest first.", .params = &.{computer}, .shape = .rows, .refusals = &.{.unknown_computer}, .empty = "No checkpoint." },
    .{
        .action = .checkpoints_restore,
        .kind = "destructive",
        .about = "Puts a computer's disk back to a checkpoint.",
        .params = &.{ computer, arg("checkpoint", .{ .id = .checkpoint }, "The checkpoint's id.") },
        .shape = .accepted,
        .refusals = &.{ .unknown_computer, .unknown_checkpoint, .operation_under_way, .table_full },
    },
    .{
        .action = .checkpoints_fork,
        .kind = "granting",
        .about = "Makes a new computer, a fork, from a checkpoint of a computer. It takes none of its source's hosts, rules, services or secrets. It starts closed when its source is closed, and limited otherwise, so it reaches nothing until you allow a host.",
        .params = &.{ computer, arg("checkpoint", .{ .id = .checkpoint }, "The checkpoint's id."), textArg("name", name_max, .computer_name, "The fork's name: lowercase letters, digits and -, starting with a letter.") },
        .shape = .accepted,
        .refusals = &.{ .unknown_computer, .unknown_checkpoint, .table_full, .disk_too_small },
    },
    .{
        .action = .checkpoints_diff,
        .kind = "read",
        .about = "Lists the files that differ between two checkpoints of a computer, and the gaps, what its record is missing of them.",
        .params = &.{ computer, arg("from", .{ .id = .checkpoint }, "The checkpoint the comparison starts from."), arg("to", .{ .id = .checkpoint }, "The checkpoint the comparison ends at.") },
        .shape = .rows,
        .refusals = &.{ .unknown_computer, .unknown_checkpoint },
        .empty = "No file differs.",
    },
    // links
    .{ .action = .links_list_pending, .kind = "read", .about = "Lists the links that wait for your answer: URLs a program inside a computer asked to open in your Mac's browser.", .shape = .rows, .empty = "No link waits." },
    .{
        .action = .links_approve,
        .kind = "granting",
        .about = "Opens a link in your Mac's browser. When its URL carries a redirect_uri on the computer's loopback, it also opens a port on your Mac that takes that one response and then closes. With --server, both are on that server.",
        .params = &.{arg("link", .{ .id = .link }, "The link's id.")},
        .shape = .accepted,
        .refusals = &.{ .unknown_link, .port_busy, .expired },
    },
    .{ .action = .links_deny, .kind = "protective", .about = "Denies a link: it is not opened.", .params = &.{arg("link", .{ .id = .link }, "The link's id.")}, .shape = .accepted, .refusals = &.{ .unknown_link, .expired } },
    // ports
    .{
        .action = .ports_list,
        .kind = "read",
        .about = "Lists the ports opened on your Mac, each with its address, the ports each computer reports it listens on, and the ports you pre-granted, of every computer or of one. What a computer reports is unverified. With --server, the ports are opened on that server.",
        .params = &.{optionalArg("computer", .{ .id = .computer }, "Only this computer's.")},
        .shape = .rows,
        .refusals = &.{.unknown_computer},
        .empty = "No port is open, listened on or pre-granted.",
    },
    .{
        .action = .ports_open,
        .kind = "granting",
        .about = "Opens a port of a computer on your Mac, at http://<port>.c<computer>.localhost:<port on your Mac>. A forward reaches the port inside the computer; the preview takes port 0, and only Ravine's preview window can use it: its proxy asks for a key this command does not print. With --server, the port opens on that server, which alone reaches it, and not on your Mac.",
        .params = &.{
            computer,
            arg("guest_port", .{ .number = .{ .min = 0, .max = std.math.maxInt(u16) } }, "The port inside the computer: 0 for the preview."),
            optionalArg("kind", .{ .choice = words(OpenKind) }, "forward, the default, or preview."),
        },
        .shape = .accepted,
        .refusals = &.{ .unknown_computer, .invalid_state, .port_busy, .invalid_input },
    },
    .{ .action = .ports_close, .kind = "protective", .about = "Closes a port. A pre-grant does not open it again until you grant it again.", .params = &.{arg("port", .{ .id = .port }, "The port's id.")}, .shape = .accepted, .refusals = &.{ .unknown_port, .operation_under_way } },
    .{
        .action = .ports_grant,
        .kind = "granting",
        .about = "Pre-grants ports of a computer: each it listens on, now or later, opens on your Mac, or on the server --server names, without a click. Kept across stops and starts.",
        .params = &.{ computer, textArg("ports", 11, .any, "A port from 1024, or a range first-last, such as 5000-5999.") },
        .shape = .accepted,
        .refusals = &.{ .unknown_computer, .port_grant_overlaps },
    },
    .{
        .action = .ports_revoke,
        .kind = "protective",
        .about = "Takes back a pre-grant, named as it was granted: the ports it opened close.",
        .params = &.{ computer, textArg("ports", 11, .any, "The port from 1024, or the range first-last, as it was granted.") },
        .shape = .accepted,
        .refusals = &.{ .unknown_computer, .unknown_port_grant },
    },
    // record
    .{
        .action = .record_query,
        .kind = "read",
        .about = "Prints a computer's record, or the engine's own, oldest line first. A fact is what Ravine saw from outside the computer; a report is what a program inside told Ravine, and is unverified; a gap is what the record is missing.",
        .params = &.{
            record_computer,
            flag("since", .time, "Only lines written at this time or after."),
            flag("until", .time, "Only lines written before this time."),
            list("kind", .{ .choice = words(api.RecordKind) }, false, @typeInfo(api.RecordKind).@"enum".field_names.len, "Only lines of the kinds given. model_call, tool_call, file_change, host_reached and gap are facts of that kind, control is what Ravine itself did, and report is every report."),
            flagOr("is", .{ .choice = words(api.RecordIs) }, "all", "Only facts, only reports, or both."),
            flag("limit", .{ .number = .{ .min = 0, .max = std.math.maxInt(u32) } }, "At most this many lines."),
            flag("after", .{ .number = .{ .min = 0, .max = std.math.maxInt(u64) } }, "Only lines numbered after this one."),
        },
        .shape = .record,
        .refusals = &.{ .unknown_computer, .invalid_input },
        .empty = "No line.",
    },
    .{ .action = .record_head, .kind = "read", .about = "Prints the number, hash and time of the last line of a computer's record, or of the engine's own.", .params = &.{record_computer}, .shape = .one, .refusals = &.{.unknown_computer} },
    .{ .action = .record_verify, .kind = "read", .about = "Checks every line of a computer's record, or of the engine's own, against the line before it. Exits with 1 when a line is damaged.", .params = &.{record_computer}, .shape = .one, .refusals = &.{.unknown_computer}, .passes = "ok" },
    .{
        .action = .record_opinions,
        .kind = "read",
        .about = "Prints the matcher's opinions about a computer's facts and reports, stored apart from the record. An opinion is never a fact.",
        .params = &.{
            computer,
            flag("limit", .{ .number = .{ .min = 0, .max = std.math.maxInt(u32) } }, "At most this many lines."),
            flag("after", .{ .number = .{ .min = 0, .max = std.math.maxInt(u64) } }, "Only lines numbered after this one."),
        },
        .shape = .record,
        .refusals = &.{ .unknown_computer, .invalid_input },
        .empty = "No opinion.",
    },
    // receipts
    .{
        .action = .receipts_list,
        .kind = "read",
        .about = "Lists a computer's receipts: one for each checkpoint, from the checkpoint before it.",
        .params = &.{ computer, flag("since", .time, "Only receipts that end at this time or after."), flag("until", .time, "Only receipts that end before this time.") },
        .shape = .rows,
        .refusals = &.{.unknown_computer},
        .empty = "No receipt.",
    },
    .{
        .action = .receipts_get,
        .kind = "read",
        .about = "Prints a receipt: the facts Ravine saw from outside the computer, and the gaps, what its record is missing. Name it by its id, or by a computer and two checkpoints, the first of which may be of a computer it was forked from.",
        .params = &receipt_target,
        .forms = receipt_forms,
        .shape = .one,
        .refusals = &.{ .unknown_computer, .unknown_checkpoint, .unknown_receipt },
    },
    .{
        .action = .receipts_export,
        .kind = "read",
        .about = "Prints a receipt as Markdown or as JSON lines, or writes it to a path, as a bundle of files or as one file. Name it as receipts get does. The engine renders it, so the app's copy and export buttons give the same bytes.",
        .params = &(receipt_target ++ [_]Param{
            flagOr("format", .{ .choice = words(api.ExportFormat) }, "markdown", "Markdown, JSON lines, or a bundle of files, which needs --dest-path."),
            on("include_record", "Adds the record's lines."),
            on("include_diffs", "Adds the file changes between the two checkpoints."),
            flag("dest_path", .path, "Writes the export at this path, outside the engine's data, instead of printing it. One file takes the place of a file already there. A bundle takes the place of an empty directory or of an earlier bundle, and is never written over a directory that holds anything else."),
        }),
        .forms = receipt_forms,
        .needs = &.{.{ .choice = "format", .word = "bundle", .needs = "dest_path", .why = "A bundle is several files" }},
        .shape = .export_text,
        .refusals = &.{ .unknown_computer, .unknown_checkpoint, .unknown_receipt, .invalid_input, .not_allowed, .write_failed, .source_full },
    },
    // extensions
    .{
        .action = .extensions_list,
        .kind = "read",
        .about = "Lists the extensions the engine holds, those Ravine ships and those you imported, each with the computers it is installed on, enabled or disabled.",
        .shape = .rows,
        .empty = "No extension.",
    },
    .{
        .action = .extensions_inspect,
        .kind = "read",
        .about = "Prints what an extension grants: every host it allows and reads, its secret templates, rules, decoders and panels, and its digest, which an install or an enable confirms. With --computer, also what installing or enabling it there would add.",
        .params = &.{ extension_id, flag("computer", .{ .id = .computer }, "The computer an install or an enable would change.") },
        .shape = .one,
        .refusals = &.{ .unknown_extension, .unknown_computer },
    },
    .{
        .action = .extensions_import,
        .kind = "read",
        .about = "Imports an extension's manifest: Ravine keeps it, and changes no computer until you install it. Prints its id and digest.",
        .params = &.{textArg("manifest", api.Path.capacity, .any, "The manifest's path, or - to read it from standard input.")},
        .shape = .one,
        .refusals = &.{ .manifest_refused, .already_imported, .shipped_with_ravine, .table_full, .write_failed },
    },
    .{
        .action = .extensions_install,
        .kind = "granting",
        .about = "Installs an extension on a computer: every host it allows and reads that the computer lacks, and every rule it brings, at once. Without --digest it prints the grants and their digest and changes nothing: run it again with --digest to confirm them.",
        .params = &.{ computer, extension_id, digest_flag },
        .shape = .accepted,
        .refusals = &.{ .unknown_extension, .changed_since_shown, .unknown_computer, .extension_installed, .rule_id_taken, .operation_under_way, .table_full },
    },
    .{
        .action = .extensions_disable,
        .kind = "protective",
        .about = "Disables an extension on a computer: its rules are taken out, its hosts stay. Enable it again to put its rules back.",
        .params = &.{ computer, extension_id },
        .shape = .accepted,
        .refusals = &.{ .unknown_computer, .extension_not_installed, .operation_under_way },
    },
    .{
        .action = .extensions_enable,
        .kind = "granting",
        .about = "Enables an extension installed and disabled on a computer: what it brings that the computer lacks is added again. Without --digest it prints the grants and their digest and changes nothing: run it again with --digest to confirm them.",
        .params = &.{ computer, extension_id, digest_flag },
        .shape = .accepted,
        .refusals = &.{ .unknown_extension, .changed_since_shown, .unknown_computer, .extension_not_installed, .extension_enabled, .rule_id_taken, .operation_under_way, .table_full },
    },
    .{
        .action = .extensions_remove,
        .kind = "protective",
        .about = "Removes an extension you imported: Ravine no longer keeps it. One enabled on a computer is disabled first.",
        .params = &.{extension_id},
        .shape = .accepted,
        .refusals = &.{ .unknown_extension, .shipped_with_ravine, .extension_enabled, .write_failed },
    },
    // panels
    .{
        .action = .panels_list,
        .kind = "read",
        .about = "Lists the panels of every extension the engine knows: its extension, its id, its title and the screen it is shown on. A panel whose spec is refused is listed by its name in the manifest, with the rule it breaks.",
        .params = &.{flag("where", .{ .choice = words(api.PanelWhere) }, "Only the panels shown on this screen.")},
        .shape = .panel_list,
        .empty = "No panel.",
    },
    .{
        .action = .panels_show,
        .kind = "read",
        .about = "Shows a panel of an extension over a computer's record, as the engine folds it: its summaries, tables and lists, the same the app shows.",
        .params = &.{
            computer,
            textArg("extension", api.ExtensionId.capacity, .any, "The extension's id, such as anthropic."),
            textArg("panel", api.PanelId.capacity, .any, "The panel's id, such as anthropic-traffic, or its name in the extension's manifest."),
        },
        .shape = .panel,
        .refusals = &.{ .unknown_computer, .unknown_panel, .panel_refused, .not_allowed },
    },
};

const extension_id = textArg("id", api.ExtensionId.capacity, .any, "The extension's id, such as anthropic.");
const digest_flag = flag("digest", .{ .text = 64 }, "The digest the grants showed, 64 hex digits: what is installed is what was shown.");

/// The flags every command takes.
pub const global_params = [_]Param{
    flag("data", .path, "The engine's data directory. Without it: $RAVINE_DATA, else ~/Library/Application Support/Ravine on a Mac, and $XDG_DATA_HOME/ravine or ~/.local/share/ravine on Linux."),
    on("json", "Prints one JSON object per line, each with \"v\":10. A line of the record keeps the record's own \"v\":1. An error goes to standard error as one such line."),
    on("help", "Prints how to use ravine, a group or an action. -h is the same."),
    on("version", "Prints the command's version and the protocol version it speaks. With --json, one line: {\"v\":10,\"program\":\"ravine\",\"version\":...,\"protocol\":10}."),
    on("llms", "Prints, as one JSON object, every group, action, argument, flag, output and exit code: for a program that drives ravine."),
    on("schema", "Prints the JSON Schema of the arguments of every action, one per line; after a group, of its actions; after an action, of that one."),
    flag("server", .{ .text = host_name_max }, "The registered server the action is carried out on, as ravine server list names it; local is this machine. Without it: this machine, or the server a computer is named with, as api.devbox."),
    flag("host", .{ .text = host_name_max }, "Alias for --server. The registered server the action is carried out on, as ravine server list names it; local is this machine. Without it: this machine, or the server a computer is named with, as api.devbox. For secrets add, whose own --host names where a secret is sent, it comes before the action."),
};

/// The longest name of a registered host.
const host_name_max = @import("io").hosts.name_max;

/// The actions with a flag of their own named as a flag of every command: `secrets add --host`
/// names the hosts a secret is sent to, and was there before `--host` named the host a command
/// runs on. After such an action the word is its own (`parse.zig`).
const own_global_names = [_]struct { action: Action, name: []const u8 }{
    .{ .action = .secrets_add, .name = "host" },
};

fn ownsGlobalName(action: Action, name: []const u8) bool {
    for (own_global_names) |own| {
        if (std.mem.eql(u8, @tagName(own.action), @tagName(action)) and std.mem.eql(u8, own.name, name)) return true;
    }
    return false;
}

/// The group of each action, and its name in the group, as the protocol names them.
const groups_and_names = blk: {
    @setEvalBranchQuota(100_000);
    const all = std.enums.values(Action);
    var groups: [all.len]api.Group = undefined;
    var names: [all.len][]const u8 = undefined;
    for (all, 0..) |action, i| {
        const tag = @tagName(action);
        const end = std.mem.indexOfScalar(u8, tag, '_') orelse @compileError("an action not named <group>_<action>: " ++ tag);
        groups[i] = std.meta.stringToEnum(api.Group, tag[0..end]) orelse @compileError("an action of no group: " ++ tag);
        names[i] = tag[end + 1 ..];
    }
    break :blk .{ groups, names };
};

pub fn groupOf(action: Action) api.Group {
    return groups_and_names[0][@backingInt(action)];
}

pub fn nameOf(action: Action) []const u8 {
    return groups_and_names[1][@backingInt(action)];
}

pub fn specOf(action: Action) *const Spec {
    return &specs[@backingInt(action)];
}

pub fn groupAbout(group: api.Group) []const u8 {
    return switch (group) {
        .engine => "The engine's status, its whole state, its events as they happen, and stopping it.",
        .computers => "Set up computers, list them, start, stop, pause, resume and drop them.",
        .network => "What a computer's network reaches: its mode, the hosts it may reach, its rules, and the requests it holds for your answer.",
        .secrets => "Secrets, added from your Mac and attached to computers, which see only placeholders.",
        .checkpoints => "Checkpoints of a computer's disk: take them, list them, restore one, fork from one, compare two.",
        .links => "URLs a program inside a computer asked to open in your Mac's browser.",
        .ports => "A computer's ports, opened on your Mac, the ports it reports it listens on, and the ports you pre-granted.",
        .record => "A computer's record, or the engine's own: the facts Ravine saw and the reports programs inside told it, as JSON lines.",
        .receipts => "What happened in a computer between two checkpoints, across forks, and its export.",
        .extensions => "Extensions: import one, see what it grants, install it on a computer, disable and enable it there, and remove it.",
        .panels => "What extensions show of a computer's record: summaries, tables and lists the engine folds from it.",
    };
}

/// What each line an action prints with `--json` holds, but the `v` every line carries first.
pub fn Line(comptime action: Action) type {
    return switch (action) {
        .engine_status => api.EngineStatus,
        .engine_snapshot => Projection,
        .engine_follow => FollowLine,
        .engine_stop => EngineStopLine,
        .computers_list => ComputerLine,
        .computers_get => api.ComputerSummary,
        .computers_ssh_info => api.SshInfo,
        .network_list_hosts => api.HostLists,
        .network_list_rules => api.RuleList,
        .network_list_asks => api.AskList,
        .secrets_list => api.SecretSummary,
        .checkpoints_list => api.CheckpointRow,
        .checkpoints_diff => DiffLine,
        .links_list_pending => api.LinkRow,
        .ports_list => PortsLine,
        .record_query => RecordLine,
        .record_head => api.RecordHead,
        .record_verify => api.RecordVerify,
        .record_opinions => OpinionLine,
        .receipts_list => api.ReceiptSummary,
        .receipts_get => api.Receipt,
        .receipts_export => ExportLine,
        .extensions_list, .extensions_inspect => ExtensionsLine,
        .extensions_import => api.ExtensionImported,
        .extensions_install, .extensions_disable, .extensions_enable, .extensions_remove => api.Accepted,
        .panels_list => PanelRow,
        .panels_show => PanelLine,
        .computers_setup, .computers_import => ImportLine,
        .computers_start, .computers_stop, .computers_pause, .computers_resume, .computers_drop => api.Accepted,
        .network_set_mode, .network_allow_host, .network_revoke_host, .network_read_host, .network_unread_host => api.Accepted,
        .network_add_rule, .network_remove_rule, .network_ask_unlisted, .network_answer_ask, .network_dismiss_ask => api.Accepted,
        .network_grant_service, .network_revoke_service => api.Accepted,
        .secrets_add, .secrets_attach, .secrets_detach, .secrets_delete => api.Accepted,
        .checkpoints_create, .checkpoints_restore, .checkpoints_fork => api.Accepted,
        .links_approve, .links_deny, .ports_open, .ports_close, .ports_grant, .ports_revoke => api.Accepted,
    };
}

/// A line of `computers list`: the host the computer is on, `local` for this machine, then what
/// its engine says of it (`multi-host-fleet`). `ssh_alias` is what `ssh` is given from this
/// machine: the computer's name, and `name.host` for a computer of another.
pub const ComputerLine = struct {
    host: []const u8,
    id: api.ComputerId,
    name: api.ComputerName,
    state: api.ComputerState,
    network_mode: api.NetworkMode,
    ssh_alias: []const u8,
    last_checkpoint: ?api.CheckpointId,
    parent_computer: ?api.ComputerId,
    parent_checkpoint: ?api.CheckpointId,
    op: ?api.OperationId,
    services: api.List(api.ServiceGrant, api.services_max),
    pause_cause: ?api.PauseCause,

    /// The line of `row`, a computer of `on_host`, reached from this machine as `ssh_alias`.
    pub fn of(on_host: []const u8, ssh_alias: []const u8, row: *const api.ComputerSummary) ComputerLine {
        var out: ComputerLine = undefined;
        out.host = on_host;
        out.ssh_alias = ssh_alias;
        inline for (comptime std.meta.fieldNames(api.ComputerSummary)) |field| {
            if (comptime !std.mem.eql(u8, field, "ssh_alias")) @field(out, field) = @field(row.*, field);
        }
        return out;
    }
};

comptime {
    // Every field of the engine's row is in the line, under its name, after the host.
    const row = std.meta.fieldNames(api.ComputerSummary);
    const line = std.meta.fieldNames(ComputerLine);
    if (line.len != row.len + 1) @compileError("a line of computers list is the host and every field of the engine's row");
    for (row, line[1..]) |a, b| {
        if (!std.mem.eql(u8, a, b)) @compileError("a line of computers list holds the engine's fields in their order: " ++ a);
    }
}

/// A line of `checkpoints diff`: a file that differs, as the engine's row, or something the record
/// is missing of the files that do, as a receipt's gap. Each is written as itself, with no word of
/// which it is: only a gap's `kind` is `gap`.
pub const DiffLine = union(enum) {
    row: api.DiffRow,
    gap: api.Fact,
};

/// What `ports open` opens: a forward to a port of the computer, or its preview.
pub const OpenKind = enum { forward, preview };

/// A line of `ports list`: a port opened on your Mac, a port a computer reports it listens on,
/// or a range of ports you pre-granted.
pub const PortsLine = union(enum) {
    port: api.PortRow,
    listener: api.ListenerRow,
    grant: api.PortRange,
};

/// A line of `engine follow`: the whole state, an event, or a `resync`, after which the whole
/// state follows again.
pub const FollowLine = union(enum) {
    state: Projection,
    event: api.EventRecord,
    resync: api.Resync,
};

/// The line of `engine stop --json`.
pub const EngineStopLine = struct {
    stopping: bool,
};

/// A line of `extensions list --json`, one per extension, or of `extensions inspect --json`: the
/// engine's own JSON object, with `v` first.
pub const ExtensionsLine = struct {
    json: []const u8,
};

/// A line of `receipts export --json`: the export's text, or where the engine wrote it.
pub const ExportLine = union(enum) {
    text: []const u8,
    written: api.Path,
};

/// A line of `panels list`: a panel, and the screen it is shown on, or why its spec is refused.
pub const PanelRow = struct {
    extension: []const u8,
    /// The id its spec gives; for a panel whose spec is refused, its name in the manifest.
    panel: []const u8,
    title: ?[]const u8,
    /// The screen it is shown on; none for a panel whose spec is refused.
    where: ?api.PanelWhere,
    /// The rule of the spec it breaks, or `MissingFile`; none for a panel the engine shows.
    refused: ?[]const u8,
};

/// A line of `panels show --json`: what the engine wrote of the panel, its fields as it wrote
/// them after `v`. `widgets` follows them, each a summary, a table or a list.
/// What `computers setup` and `computers import` print: the engine's acceptance, as any call's;
/// then, when there is an import, its line once it ended (`files_imported`), done or failed.
pub const ImportLine = struct { accepted: api.Accepted, imported: api.FilesImported };

pub const PanelLine = struct {
    id: []const u8,
    title: []const u8,
    where: api.PanelWhere,
    rows: []const u8,
    read: u64,
    skipped: u64,
    counted: u64,
    calls_split: u64,
};

/// A line of the record, as the recorder writes it. The fields after `kind` depend on the kind.
pub const RecordLine = struct {
    seq: u64,
    prev: [32]u8,
    time: []const u8,
    computer: []const u8,
    source: []const u8,
    is: []const u8,
    kind: []const u8,
};

/// A line of the matcher's opinions (`opinions.jsonl`), stored apart from the record.
pub const OpinionLine = struct {
    classifier: []const u8,
    version: u32,
    process: u64,
    opinion: []const u8,
};

/// The line an error prints on standard error with `--json`.
pub const ErrorLine = struct {
    @"error": []const u8,
    exit: u8,
    message: []const u8,
};

/// The exit codes, from `mvp-api-v2` and `ravine-command`.
pub const Exit = enum(u8) {
    done = 0,
    refused = 1,
    failed = 2,
    engine_unreachable = 3,
    cut_line = 4,

    pub fn about(e: Exit) []const u8 {
        return switch (e) {
            .done => "Done.",
            .refused => "Refused with a named error: by the engine, or before the call is sent when the engine's validation refuses its input whatever its state (invalid_host, invalid_input); or a check failed: record verify found a damaged line.",
            .failed => "Wrong arguments or flags, no data directory, or a failure on the way: an engine of another protocol version or of another user, an engine rebuilt with a new history while the command ran, a reply the protocol does not allow, a call whose outcome is unknown, or a read or a write that failed.",
            .engine_unreachable => "No engine answers on the data directory's socket.",
            .cut_line => "engine follow was stopped by a signal while a reader did not read what it printed: what it printed may end inside a line, which a program that reads the lines drops.",
        };
    }
};

/// The reads the command has no action for, each for its reason.
/// `ports_preview_key`: the key lets whoever holds it go out as the computer, with its secrets. It
/// is for the window that shows the preview, and a terminal's text is kept, copied and piped.
/// `record_browse`: newest-first disk paging and substring search for the Mac app's Record view;
/// the command already exposes the full record through `ravine record query` for ordinary tools.
const not_said = [_][]const u8{ "ports_preview_key", "record_browse" };

/// Which half of the protocol an action's call is in: a mutating call, a read, or an engine
/// control/stream message of its own (`engine follow`, `engine stop`).
pub const Half = enum { mutation, read, follow, control };

pub fn halfOf(comptime action: Action) Half {
    const group = @tagName(groupOf(action));
    const name = nameOf(action);
    if (@hasField(api.MutationCall, group)) {
        if (@hasField(@FieldType(api.MutationCall, group), name)) return .mutation;
    }
    if (@hasField(api.ReadCall, group)) {
        if (@hasField(@FieldType(api.ReadCall, group), name)) return .read;
    }
    if (std.mem.eql(u8, group, "engine") and std.mem.eql(u8, name, "follow")) return .follow;
    if (std.mem.eql(u8, group, "engine") and std.mem.eql(u8, name, "stop")) return .control;
    @compileError("not a call of the protocol: " ++ @tagName(action));
}

comptime {
    @setEvalBranchQuota(400_000);
    // The table holds every action once, in the order of `Action`.
    if (specs.len != std.enums.values(Action).len) @compileError("the table does not hold every action once");
    for (specs, 0..) |s, i| {
        if (@backingInt(s.action) != i) @compileError("the table is not in the order of Action at " ++ @tagName(s.action));
    }
    // Every call of the protocol is an action of the command, but for the reads of `not_said`.
    for (not_said) |name| {
        if (@hasField(Action, name)) @compileError("said to have no action in the command, and has one: " ++ name);
        const group, const action = std.mem.cutScalar(u8, name, '_') orelse @compileError("not a read of the protocol: " ++ name);
        if (!@hasField(api.ReadCall, group) or !@hasField(@FieldType(api.ReadCall, group), action)) @compileError("not a read of the protocol: " ++ name);
    }
    for (.{ api.MutationCall, api.ReadCall }) |Half_| {
        const half = @typeInfo(Half_).@"union";
        for (half.field_names, half.field_types) |group, Actions| {
            for (@typeInfo(Actions).@"union".field_names) |a| {
                const said = for (not_said) |name| {
                    if (std.mem.eql(u8, name, group ++ "_" ++ a)) break false;
                } else true;
                if (said and !@hasField(Action, group ++ "_" ++ a)) @compileError("the call " ++ group ++ "." ++ a ++ " has no action in the command");
            }
        }
    }
    // Every action is a call of the protocol, or the one stream; a read is said to be one, and
    // the stream too.
    var streams: usize = 0;
    var controls: usize = 0;
    for (specs) |s| {
        const read = std.mem.eql(u8, s.kind, "read");
        const stream = std.mem.eql(u8, s.kind, "stream");
        switch (halfOf(s.action)) {
            .read => if (!read) @compileError("a read not said to be one: " ++ @tagName(s.action)),
            .mutation => if (read or stream) @compileError("a mutating call said to be a read or a stream: " ++ @tagName(s.action)),
            .follow => {
                if (!stream) @compileError("not a call of the protocol: " ++ @tagName(s.action));
                streams += 1;
            },
            .control => {
                if (read or stream) @compileError("a control action said to be a read or a stream: " ++ @tagName(s.action));
                controls += 1;
            },
        }
    }
    if (streams != 1) @compileError("the command follows the engine in one action");
    if (controls != 1) @compileError("the command stops the engine in one action");
    for (specs) |s| {
        // Arguments come before the optional ones, and every name is used once in an action.
        var optional_seen = false;
        for (s.params, 0..) |p, i| {
            if (!p.flag) {
                if (!p.required) optional_seen = true else if (optional_seen) @compileError("a required argument after an optional one in " ++ @tagName(s.action));
            }
            if (p.most == 0) @compileError("a parameter that cannot be given in " ++ @tagName(s.action));
            // A flag named `value` would carry a secret's value on the command line: the parser
            // refuses it, whatever the action.
            if (std.mem.eql(u8, p.name, "value")) @compileError("a parameter named value in " ++ @tagName(s.action));
            for (s.params[0..i]) |q| {
                if (std.mem.eql(u8, p.name, q.name)) @compileError("two parameters named " ++ p.name ++ " in " ++ @tagName(s.action));
            }
            for (global_params) |q| {
                if (!std.mem.eql(u8, p.name, q.name)) continue;
                // An argument in its place is never read as `--host`. A flag of that name would
                // be, but after the one action that owns it.
                if (std.mem.eql(u8, q.name, "host") and (!p.flag or ownsGlobalName(s.action, p.name))) continue;
                @compileError("a parameter named as a flag of every command: " ++ p.name);
            }
            switch (p.value) {
                .text => {},
                .id, .choice, .number, .time, .path, .fd, .on => switch (p.rule) {
                    .any => {},
                    .computer_name, .secret_name, .env_var, .label, .host, .guest_path => @compileError("a rule on what is no text: " ++ p.name),
                },
            }
        }
        // Forms: two or more, apart from each other, of parameters that may each be left out
        // once, with no default: a form is given whole or not at all.
        if (s.forms.len == 1) @compileError("one form is no choice, in " ++ @tagName(s.action));
        for (s.forms, 0..) |form, i| {
            if (form.len == 0) @compileError("an empty form in " ++ @tagName(s.action));
            for (form) |n| {
                const p = paramNamed(&s, n) orelse @compileError("a form names no parameter of " ++ @tagName(s.action) ++ ": " ++ n);
                if (p.required or p.default != null or p.most != 1) @compileError("a parameter of a form is required, has a default or is a list: " ++ n);
                for (s.forms[0..i]) |other| for (other) |m| {
                    if (std.mem.eql(u8, n, m)) @compileError("two forms of " ++ @tagName(s.action) ++ " share " ++ n);
                };
            }
        }
        for (s.exclusive) |n| if (!hasParam(&s, n)) @compileError("an exclusive set names no parameter of " ++ @tagName(s.action) ++ ": " ++ n);
        // What a word needs: a word of a choice of the action, and an optional parameter of it.
        for (s.needs) |n| {
            const choice = paramNamed(&s, n.choice) orelse @compileError("a need names no parameter of " ++ @tagName(s.action) ++ ": " ++ n.choice);
            const words_of = switch (choice.value) {
                .choice => |ws| ws,
                .id, .text, .number, .time, .path, .fd, .on => @compileError("a need is of a parameter that is no choice: " ++ n.choice),
            };
            for (words_of) |w| {
                if (std.mem.eql(u8, w, n.word)) break;
            } else @compileError("a need names no word of " ++ n.choice ++ ": " ++ n.word);
            const needed = paramNamed(&s, n.needs) orelse @compileError("a need names no parameter of " ++ @tagName(s.action) ++ ": " ++ n.needs);
            if (needed.required) @compileError("a need of a parameter always given: " ++ n.needs);
        }
        // The field that says a check passed is a `bool` of the answer.
        if (s.passes) |field| {
            const T = Line(s.action);
            if (!@hasField(T, field) or @FieldType(T, field) != bool) @compileError("the answer of " ++ @tagName(s.action) ++ " has no bool " ++ field);
        }
    }
}

fn paramNamed(s: *const Spec, name: []const u8) ?Param {
    for (s.params) |p| {
        if (std.mem.eql(u8, p.name, name)) return p;
    }
    return null;
}

pub fn hasParam(s: *const Spec, name: []const u8) bool {
    for (s.params) |p| {
        if (std.mem.eql(u8, p.name, name)) return true;
    }
    return false;
}

// ---------------------------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------------------------

const testing = std.testing;

test "an action's group and name are the protocol's" {
    try testing.expectEqual(api.Group.computers, groupOf(.computers_ssh_info));
    try testing.expectEqualStrings("ssh_info", nameOf(.computers_ssh_info));
    try testing.expectEqual(api.Group.links, groupOf(.links_list_pending));
    try testing.expectEqualStrings("list_pending", nameOf(.links_list_pending));
    for (std.enums.values(Action)) |a| {
        try testing.expectEqual(a, specOf(a).action);
        try testing.expect(specOf(a).about.len > 0);
    }
}

/// Whether `text` matches a pattern of the form `^[first][rest]*$` or `^[rest]+$`, as the
/// patterns above are written: a class is characters and ranges `a-z`; `-` is itself when last.
fn matches(pattern: []const u8, text: []const u8) bool {
    const Class = struct {
        set: []const u8,
        fn has(set: []const u8, ch: u8) bool {
            var i: usize = 0;
            while (i < set.len) {
                if (i + 2 < set.len and set[i + 1] == '-') {
                    if (ch >= set[i] and ch <= set[i + 2]) return true;
                    i += 3;
                } else {
                    if (ch == set[i]) return true;
                    i += 1;
                }
            }
            return false;
        }
    };
    var classes: [2][]const u8 = undefined;
    var n: usize = 0;
    var i: usize = 1;
    while (i < pattern.len and pattern[i] == '[') {
        const end = std.mem.indexOfScalarPos(u8, pattern, i, ']').?;
        classes[n] = pattern[i + 1 .. end];
        n += 1;
        i = end + 1;
        if (pattern[i] == '*' or pattern[i] == '+') break;
    }
    const plus = pattern[i] == '+';
    if (text.len == 0) return false;
    if (n == 2) {
        if (!Class.has(classes[0], text[0])) return false;
        for (text[1..]) |ch| if (!Class.has(classes[1], ch)) return false;
        return true;
    }
    std.debug.assert(plus);
    for (text) |ch| if (!Class.has(classes[0], ch)) return false;
    return true;
}

test "each rule's pattern takes what the rule takes, and nothing else" {
    var prng: std.Random.DefaultPrng = .init(11);
    const random = prng.random();
    const alphabet = "azAZ09-_. ~\x7f\x00";
    var buf: [8]u8 = undefined;
    for (0..20_000) |_| {
        const len = random.intRangeAtMost(usize, 0, buf.len);
        for (buf[0..len]) |*ch| ch.* = if (random.boolean()) alphabet[random.uintLessThan(usize, alphabet.len)] else random.int(u8);
        const t = buf[0..len];
        inline for (.{ TextRule.computer_name, TextRule.secret_name, TextRule.env_var }) |r| {
            try testing.expectEqual(r.valid(t), matches(r.pattern().?, t));
        }
        // An empty label is no label: the command takes none.
        try testing.expectEqual(TextRule.label.valid(t) and t.len > 0, matches(TextRule.label.pattern().?, t));
    }
}
