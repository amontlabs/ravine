//! Every way a `ravine` command ends without doing what it was asked, each with its name, its exit
//! code and a sentence that says what happened. A name is the protocol's when the protocol has
//! one: the engine's refusals keep theirs, and so do the client's failures the protocol names.

const std = @import("std");
const engine = @import("engine");
const client_mod = @import("client");
const extensions = @import("extensions");
const printable = @import("io").printable;
const parse = @import("parse.zig");
const table = @import("table.zig");
const text = @import("text.zig");

const api = engine.api;
const Exit = table.Exit;

/// An extension that was not imported: the refusal, and the file, the line and the reason in
/// words when this build knows them.
pub const ManifestRefused = struct {
    refusal: api.ImportRefusal,
    said_buf: [extensions.refusal.text_max]u8 = undefined,
    said_len: u16 = 0,

    /// `refused`, of the manifest file called `name`, or of standard input when it is empty.
    pub fn of(refusal: api.ImportRefusal, refused: *const extensions.refusal.Refused, name: []const u8) ManifestRefused {
        var r: ManifestRefused = .{ .refusal = refusal };
        r.said_len = @intCast(refused.text(&r.said_buf, name).len);
        return r;
    }

    pub fn said(r: *const ManifestRefused) []const u8 {
        return r.said_buf[0..r.said_len];
    }
};

pub const Failure = union(enum) {
    /// The engine refused, with its named error.
    refused: api.ErrorCode,
    /// The engine refused, and the command saw what is in the way.
    in_the_way: InTheWay,
    engine_unreachable,
    version_unsupported,
    unauthenticated,
    outcome_unknown,
    protocol_violation,
    /// The engine was rebuilt with a new history while the command ran: nothing of it is read or
    /// carried out there, where the same ids may name other rows.
    history_changed,
    socket_path_too_long,
    out_of_memory,
    /// No `--data`, no `$RAVINE_DATA`, no `$HOME`, and on Linux no `$XDG_DATA_HOME`.
    no_data_dir,
    /// The default data directory's path is longer than a path holds.
    data_dir_too_long,
    /// The command line is wrong; or it is right and gives a text the engine's validation
    /// refuses whatever its state, which is refused by the engine's name before it is sent.
    usage: parse.Usage,
    secret_value_empty,
    secret_value_too_long,
    /// More than one line was typed or pasted at the prompt.
    secret_value_lines,
    /// `secrets add` asks for the value at a prompt, and standard input is not a terminal.
    not_a_terminal,
    read_failed,
    /// What the command prints could not be written: its standard output or error. The engine's
    /// own `write_failed` is a refusal, another name.
    output_failed,
    /// The clock could not be read, to know when `engine follow` stops.
    clock_failed,
    /// `record verify` found a damaged line.
    check_failed,
    /// The process could not be kept from writing a core file, which would hold what it reads:
    /// a secret's value. It does nothing then.
    core_dumps_on,
    /// The engine refused an extension's manifest, or this command refused a file it names before
    /// sending it.
    manifest_refused: ManifestRefused,
    /// The manifest to import could not be read.
    manifest_unreadable,
    /// An install or an enable was asked with no `--digest`: the grants and their digest were
    /// printed, and nothing changed.
    digest_not_given,
    /// An import, or a setup's copy-in, ended failed or not known to be in place: its line,
    /// which names where and why.
    import_failed: api.FilesImported,
    /// `--host`, or a computer written `name.host`, names a host that is not registered.
    unknown_host,
    /// The registered host the action goes to does not answer over ssh, or runs no engine.
    host_unreachable,
    /// A registered server stayed connected and did not end what it was asked in its time: it may
    /// go on with it.
    server_stopped,
    /// The list of hosts, `hosts.json` of the data directory, is no list this command reads.
    hosts_unreadable,
    /// The action reads or writes a path of the machine its engine runs on, and was asked of
    /// another machine's engine, where the path would name another file.
    path_on_another_host,
    recipe: RecipeFailure,
};

pub const RecipeFailure = enum {
    invalid_recipe_name,
    recipe_not_found,
    recipe_source_unreadable,
    recipe_source_too_large,
    recipe_preflight_refused,
    recipe_lock_invalid,
    /// The lock is of a form an earlier Ravine wrote and this one does not read.
    recipe_lock_older,
    recipe_registry_busy,
    recipe_io_failed,
    recipe_transfer_invalid,
    recipe_transfer_failed,
    recipe_base_missing,
    recipe_build_failed,
    recipe_build_timed_out,
    recipe_disk_refused,
    recipe_not_built,
    recipe_disk_exists,
    recipe_no_space,
    recipe_cancelled,
    recipe_remote_refused,
    recipe_remote_failed,
    /// Another `ravine` is making a computer of the same name from a recipe.
    recipe_claim_busy,
    /// The engine set the computer up without the recipe's disk: the computer was dropped.
    recipe_not_stamped,
    /// The same, and the computer could not be dropped: it is there, made from the base system.
    recipe_not_stamped_kept,
    /// The host refused to make the computer from the recipe, or the command failed there.
    recipe_host_setup_refused,
    recipe_host_setup_failed,
    recipe_package_not_found,
    recipe_pin_unsatisfied,
    recipe_ambiguous_asset,
    recipe_unstated_downloads,
    recipe_resolve_failed,
    recipe_not_approved,
    /// GitHub said that a nixpkgs commit of a lock is not on the branch recipes are built from.
    recipe_branch_unverified,
    /// GitHub could not be asked whether they are.
    recipe_branch_unasked,
    /// Neither this machine nor the server can ask where the commits of a lock are from.
    recipe_server_outdated,
    /// A lock builds with a version of Nix that Ravine does not know to hold a commit to its hash.
    recipe_nix_untrusted,

    fn exit(r: RecipeFailure) Exit {
        return switch (r) {
            .invalid_recipe_name,
            .recipe_not_found,
            .recipe_source_too_large,
            .recipe_preflight_refused,
            .recipe_lock_invalid,
            .recipe_lock_older,
            .recipe_registry_busy,
            .recipe_transfer_invalid,
            .recipe_base_missing,
            .recipe_build_failed,
            .recipe_build_timed_out,
            .recipe_disk_refused,
            .recipe_not_built,
            .recipe_disk_exists,
            .recipe_no_space,
            .recipe_remote_refused,
            .recipe_claim_busy,
            .recipe_host_setup_refused,
            .recipe_package_not_found,
            .recipe_pin_unsatisfied,
            .recipe_ambiguous_asset,
            .recipe_unstated_downloads,
            .recipe_not_approved,
            .recipe_branch_unverified,
            .recipe_nix_untrusted,
            .recipe_server_outdated,
            => .refused,
            .recipe_source_unreadable,
            .recipe_io_failed,
            .recipe_transfer_failed,
            .recipe_cancelled,
            .recipe_remote_failed,
            .recipe_not_stamped,
            .recipe_not_stamped_kept,
            .recipe_host_setup_failed,
            .recipe_resolve_failed,
            .recipe_branch_unasked,
            => .failed,
        };
    }

    fn message(r: RecipeFailure) []const u8 {
        return switch (r) {
            .invalid_recipe_name => "Use 1 to 63 lowercase letters, digits or hyphens for the recipe name, starting with a letter or digit.",
            .recipe_not_found => "No recipe is registered under this name. Run ravine recipe list to see registered recipes.",
            .recipe_source_unreadable => "The recipe TOML file could not be read.",
            .recipe_source_too_large => "The recipe TOML file exceeds the parser's size limit.",
            .recipe_preflight_refused => "The recipe failed preflight.",
            .recipe_lock_invalid => "The recipe lock is damaged or does not match the recipe.",
            .recipe_lock_older => "An earlier Ravine made this recipe's lock, in a form this one does not read. Nothing is damaged. Register the recipe again with this Ravine: ravine recipe add <name> <file.toml>, without --lock.",
            .recipe_registry_busy => "Another operation holds the recipe's lock.",
            .recipe_io_failed => "Ravine could not read or write the recipe files or the computer's disk.",
            .recipe_transfer_invalid => "The recipe transfer on standard input is incomplete or invalid.",
            .recipe_transfer_failed => "The recipe and lock could not be sent over SSH.",
            .recipe_base_missing => "Ravine's Linux image is not on this machine yet, and a recipe is checked and built in a computer made from it. It comes with the first computer: run ravine computers setup <name> limited, then this command again. One that is elsewhere on this machine is named with --base-disk.",
            .recipe_build_failed => "The recipe build computer could not start or its build failed.",
            .recipe_build_timed_out => "The recipe build computer did not power off before the build deadline.",
            .recipe_disk_refused => "The recipe build did not leave a usable disk.",
            .recipe_not_built => "This host has no cached disk for the recipe. Run ravine recipe build first.",
            .recipe_disk_exists => "The destination already contains a disk.",
            .recipe_no_space => "There is too little space for the recipe disk.",
            .recipe_cancelled => "The recipe build was cancelled.",
            .recipe_remote_refused => "The host refused the recipe build.",
            .recipe_remote_failed => "The recipe build command on the host failed.",
            .recipe_claim_busy => "Another ravine is making a computer of this name from a recipe. Wait for it, or choose another name.",
            .recipe_not_stamped => "The engine set the computer up without the recipe's disk, so Ravine dropped it: no computer was made. The engine that runs may be older than this ravine.",
            .recipe_not_stamped_kept => "The engine set the computer up without the recipe's disk, and it could not be dropped: it is there, made from the base system and not from the recipe. Drop it with ravine computers drop.",
            .recipe_host_setup_refused => "The host refused to make the computer from the recipe.",
            .recipe_host_setup_failed => "The command that makes the computer from the recipe failed on the host.",
            .recipe_package_not_found => "A package named by the recipe could not be found.",
            .recipe_pin_unsatisfied => "An exact package version asked by the recipe is not offered at this nixpkgs commit.",
            .recipe_ambiguous_asset => "A GitHub release matched more than one asset for an architecture: name asset = \"...\" in the recipe.",
            .recipe_unstated_downloads => "A nixpkgs package is not prebuilt and needs downloads or compilation Nix does not state up front.",
            .recipe_resolve_failed => "Ravine could not resolve the recipe's packages in the isolated computer.",
            .recipe_not_approved => "The recipe plan was not approved: nothing was saved. Pass --yes to approve without a prompt.",
            .recipe_branch_unverified => "The recipe's lock names a nixpkgs commit that is not on nixpkgs-unstable, where recipes take their packages from: it may be anyone's. Nothing was saved or built. Let Ravine make the lock: ravine recipe remove <name> if the recipe is registered, then ravine recipe add <name> <file.toml> without --lock.",
            .recipe_branch_unasked => "This needs the internet, and GitHub did not answer: Ravine asks it whether the nixpkgs commits in the recipe's lock are nixpkgs's own. Nothing was saved or built. Check your connection, then run the same command again.",
            .recipe_server_outdated => "Nothing was sent. The recipe's lock was saved before Ravine checked where the packages of one come from. Checking it takes Ravine's Linux image, which is not on this machine, or a server whose Ravine checks it by itself, and that server's is too old to: update it, then run the command again.",
            .recipe_nix_untrusted => "The recipe's lock builds with a version of Nix that Ravine does not trust to check what it downloads: what it builds may be anyone's. Nothing was saved or built. Let Ravine make the lock: ravine recipe update <name> for a registered recipe, ravine recipe add without --lock for a new one.",
        };
    }
};

/// Whether what a registered server's own `ravine` said of a setup from a recipe came before `f`.
pub fn saidOnServer(f: Failure) bool {
    return switch (f) {
        .recipe => |r| switch (r) {
            .recipe_host_setup_refused, .recipe_host_setup_failed => true,
            .invalid_recipe_name, .recipe_not_found, .recipe_source_unreadable, .recipe_source_too_large, .recipe_preflight_refused, .recipe_lock_invalid, .recipe_lock_older, .recipe_registry_busy, .recipe_io_failed, .recipe_transfer_invalid, .recipe_transfer_failed, .recipe_base_missing, .recipe_build_failed, .recipe_build_timed_out, .recipe_disk_refused, .recipe_not_built, .recipe_disk_exists, .recipe_no_space, .recipe_cancelled, .recipe_remote_refused, .recipe_remote_failed, .recipe_claim_busy, .recipe_not_stamped, .recipe_not_stamped_kept, .recipe_package_not_found, .recipe_pin_unsatisfied, .recipe_ambiguous_asset, .recipe_unstated_downloads, .recipe_resolve_failed, .recipe_not_approved, .recipe_branch_unverified, .recipe_branch_unasked, .recipe_nix_untrusted, .recipe_server_outdated => false,
        },
        .refused, .in_the_way, .engine_unreachable, .version_unsupported, .unauthenticated, .outcome_unknown, .protocol_violation, .history_changed, .socket_path_too_long, .out_of_memory, .no_data_dir, .data_dir_too_long, .usage, .secret_value_empty, .secret_value_too_long, .secret_value_lines, .not_a_terminal, .read_failed, .output_failed, .clock_failed, .check_failed, .core_dumps_on, .manifest_refused, .manifest_unreadable, .digest_not_given, .import_failed, .unknown_host, .host_unreachable, .server_stopped, .hosts_unreadable, .path_on_another_host => false,
    };
}

/// The failure an import's line tells, when it tells one.
pub fn importCode(line: *const api.FilesImported) api.ErrorCode {
    return switch (line.outcome) {
        .failed => |code| code,
        // A line told done is no failure; one held as such is the engine's to explain.
        .done => .driver_failed,
    };
}

/// The failure of each way the client fails, by the protocol's name when it has one.
pub fn fromClient(err: client_mod.Error) Failure {
    return switch (err) {
        error.EngineUnreachable => .engine_unreachable,
        error.VersionUnsupported => .version_unsupported,
        error.Unauthenticated => .unauthenticated,
        error.OutcomeUnknown => .outcome_unknown,
        error.ProtocolViolation => .protocol_violation,
        error.SocketPathTooLong => .socket_path_too_long,
        error.OutOfMemory => .out_of_memory,
        error.HistoryChanged => .history_changed,
    };
}

/// The name a program reads: the error's in `--json`, and the manifest's.
pub fn nameOf(f: Failure) []const u8 {
    return switch (f) {
        .refused => |code| @tagName(code),
        .in_the_way => @tagName(api.ErrorCode.invalid_input),
        .usage => |*u| if (u.refusal()) |code| @tagName(code) else "usage",
        .engine_unreachable, .version_unsupported, .unauthenticated, .outcome_unknown, .protocol_violation, .history_changed => @tagName(f),
        .socket_path_too_long, .out_of_memory, .no_data_dir, .data_dir_too_long, .secret_value_empty => @tagName(f),
        .secret_value_too_long, .secret_value_lines, .not_a_terminal, .read_failed, .output_failed, .clock_failed, .check_failed, .core_dumps_on => @tagName(f),
        .manifest_refused => |*r| @tagName(r.refusal.code),
        .manifest_unreadable, .digest_not_given => @tagName(f),
        .import_failed => |*line| @tagName(importCode(line)),
        .unknown_host, .host_unreachable, .server_stopped, .hosts_unreadable, .path_on_another_host => @tagName(f),
        .recipe => |r| @tagName(r),
    };
}

/// The exit code of a refusal, by its name: a refusal that says the call never reached the
/// engine, or that its outcome is unknown, is not one the engine made.
pub fn exitOfCode(code: api.ErrorCode) Exit {
    return switch (code) {
        .engine_unreachable => .engine_unreachable,
        .version_unsupported, .unauthenticated, .outcome_unknown => .failed,
        .invalid_input, .session_evicted, .number_too_low, .content_differs, .source_full, .table_full => .refused,
        .record_behind, .not_allowed, .disk_too_small, .unknown_computer, .invalid_state => .refused,
        .operation_under_way, .computer_running, .invalid_host, .duplicate_secret_name => .refused,
        .empty_hosts, .unknown_secret, .unknown_checkpoint, .unknown_link, .port_busy, .expired, .unknown_port => .refused,
        .not_supported_in_mvp, .unknown_receipt, .write_failed, .state_damaged, .log_damaged, .driver_failed => .refused,
        .changed_since_shown, .unknown_extension, .shipped_with_ravine, .extension_enabled, .manifest_refused, .already_imported => .refused,
        .extension_installed, .extension_not_installed, .rule_id_taken => .refused,
        .unknown_panel, .panel_refused => .refused,
        .source_unreadable, .destination_exists, .import_too_large, .source_changed, .guest_disk_full, .nothing_to_import => .refused,
        .invalid_port, .service_granted, .unknown_service, .once_only => .refused,
        .port_grant_overlaps, .unknown_port_grant => .refused,
    };
}

pub fn exitOf(f: Failure) Exit {
    return switch (f) {
        .refused => |code| exitOfCode(code),
        .in_the_way => exitOfCode(.invalid_input),
        .usage => |*u| if (u.refusal()) |code| exitOfCode(code) else .failed,
        .engine_unreachable => .engine_unreachable,
        .check_failed => .refused,
        .version_unsupported, .unauthenticated, .outcome_unknown, .protocol_violation, .history_changed, .socket_path_too_long => .failed,
        .out_of_memory, .no_data_dir, .data_dir_too_long, .secret_value_empty, .secret_value_too_long => .failed,
        .secret_value_lines, .not_a_terminal, .read_failed, .output_failed, .clock_failed, .core_dumps_on => .failed,
        .manifest_refused => |*r| exitOfCode(r.refusal.code),
        .manifest_unreadable => .failed,
        .digest_not_given => .refused,
        .import_failed => |*line| exitOfCode(importCode(line)),
        .unknown_host, .path_on_another_host => .refused,
        .host_unreachable, .server_stopped => .engine_unreachable,
        .hosts_unreadable => .failed,
        .recipe => |r| r.exit(),
    };
}

/// What the engine holds that a call it refused as `invalid_input` cannot be beside.
pub const InTheWay = union(enum) {
    /// A computer has the name asked for.
    name: struct { computer: api.ComputerId, state: api.ComputerState, name: api.ComputerName },
    /// The secret is attached to the computer already, under this variable.
    attached: api.AttachmentRow,
    /// Another secret is under the variable asked for on the computer.
    variable: api.AttachmentRow,
    /// The computer has another rule of the id asked for.
    rule: struct { computer: api.ComputerId, id: api.RuleId },

    pub fn write(self: *const InTheWay, w: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (self.*) {
            .name => |*n| {
                try w.print("Computer {d}, which is {s}, already has the name ", .{ @backingInt(n.computer), switch (n.state) {
                    .setting_up => "being set up",
                    .not_observed => "not observed",
                    .stopped, .starting, .running, .stopping, .pausing, .paused, .resuming, .dropping, .restoring => @tagName(n.state),
                } });
                try printable.writeEscaped(w, n.name.slice());
                try w.writeAll(": give another.");
            },
            .attached => |*a| {
                try w.print("The secret is attached to computer {d} already, under ", .{@backingInt(a.computer)});
                try printable.writeEscaped(w, a.env_var.slice());
                try w.writeAll(".");
            },
            .variable => |*a| {
                try w.print("Secret {d} is under ", .{@backingInt(a.secret)});
                try printable.writeEscaped(w, a.env_var.slice());
                try w.print(" on computer {d} already: give another variable, or detach that secret first.", .{@backingInt(a.computer)});
            },
            .rule => |*r| {
                try w.print("Computer {d} already has another rule of the id ", .{@backingInt(r.computer)});
                try printable.writeEscaped(w, r.id.slice());
                try w.writeAll(": give another id, or remove that rule first.");
            },
        }
    }
};

/// The words of a call for the codes it shares with others: null where `aboutCode` says it all.
const Words = std.EnumArray(api.ErrorCode, ?[]const u8);

fn words(comptime own: std.enums.EnumFieldStruct(api.ErrorCode, ?[]const u8, @as(?[]const u8, null))) Words {
    return .initDefault(@as(?[]const u8, null), own);
}

const no_such_checkpoint = "The computer has no checkpoint of this id. ravine checkpoints list{server} prints those it has.";
const not_taken = "The engine does not take this call as it is. ";
const might_show_a_secret = "The engine does not print this: it might show a secret's value.";

/// What a code several calls share means for some of them, and what to do next: each is true of
/// every cause the engine has to refuse that call with that code. A cause its state can show is
/// `InTheWay`'s to name. `{server}` stands after each command given, for the flag that names the
/// server the call went to (`writeRefusal`). The engine also refuses a text that holds a secret's value, which is
/// never said nor hinted at: it would tell whoever asks that a guess is right.
const own_words: std.EnumArray(table.Action, Words) = blk: {
    @setEvalBranchQuota(100_000);
    break :blk .initDefault(words(.{}), .{
        .network_answer_ask = words(.{
            .expired = "The request changed since it was shown to you, or it is held no more: it was not answered. Look at it again with ravine network list-asks <computer>{server}, and answer it with the line and the revision printed there.",
            .invalid_input = "This answer adds a rule, and one of the computer's rules decides the request already: allow it once, or deny it.",
            .operation_under_way = "The request is answered already, or an operation is under way on the computer: ravine network list-asks <computer>{server} shows which.",
        }),
        .network_dismiss_ask = words(.{
            .expired = "The request changed since it was shown to you, or it is held no more: it was not dismissed. Look again with ravine network list-asks <computer>{server}.",
            .operation_under_way = "The request still waits for your answer, or its computer is being dropped. One that waits is answered with ravine network answer-ask{server}.",
        }),
        .links_approve = words(.{
            .expired = "The link waited too long and has expired: it was not opened. Have the program in the computer ask for it again.",
        }),
        .checkpoints_restore = words(.{ .unknown_checkpoint = no_such_checkpoint }),
        .checkpoints_fork = words(.{
            .unknown_checkpoint = no_such_checkpoint,
            .invalid_input = not_taken ++ "Check the name given.",
        }),
        .checkpoints_diff = words(.{
            .unknown_checkpoint = no_such_checkpoint,
            .not_allowed = might_show_a_secret,
        }),
        .computers_setup = words(.{ .invalid_input = not_taken ++ "Check the name, and the paths of an import." }),
        .secrets_attach = words(.{
            .invalid_input = not_taken ++ "Check the variable given.",
            .table_full = std.fmt.comptimePrint("There is no room for it: a computer holds at most {d} secrets, and all the computers of one engine {d}. Detach one with ravine secrets detach{{server}}. If the computers hold fewer, too much is under way at once: try again in a moment.", .{ engine.core.limits.secrets_per_computer, engine.core.limits.secret_attachments }),
        }),
        .secrets_detach = words(.{
            .invalid_input = "The secret is not attached to this computer.",
        }),
        .secrets_add = words(.{
            .invalid_input = "The engine does not take this secret as it is, and it was not kept. Check the name, the hosts and the value given: a value is one line of UTF-8 text, at least 8 bytes long.",
        }),
        .network_add_rule = words(.{
            .invalid_input = not_taken ++ "Check the id, the host and the values given. A path is the part of an address before the ?, with no space and no accent, and a % in it is written %25.",
        }),
        .engine_stop = words(.{
            .operation_under_way = "An operation is under way: wait until it ends, or stop the engine anyway with --force.",
            .computer_running = "A computer is not stopped: stop it first, or stop the engine alone with --force, which leaves computers running.",
        }),
        .secrets_delete = words(.{
            .operation_under_way = "The secret is being attached to a computer, detached from one or deleted: wait until that ends.",
        }),
        .ports_close = words(.{
            .operation_under_way = "The port is being opened or closed, or an operation is under way on its computer: wait until that ends.",
        }),
        .extensions_enable = words(.{
            .extension_enabled = "The extension is already enabled on this computer.",
        }),
        .receipts_export = words(.{
            .source_full = "The export is too large to print. Write it to a file with --dest-path <path>, on the machine that holds the computer.",
            .not_allowed = "The engine does not write this: the path is inside its own data, goes through a link or holds more than an earlier bundle, or the text might show a secret's value.",
        }),
        .network_list_hosts = words(.{ .not_allowed = might_show_a_secret }),
        .network_list_rules = words(.{ .not_allowed = might_show_a_secret }),
        .network_list_asks = words(.{ .not_allowed = might_show_a_secret }),
        .links_list_pending = words(.{ .not_allowed = might_show_a_secret }),
        .record_query = words(.{ .not_allowed = might_show_a_secret }),
        .record_opinions = words(.{ .not_allowed = might_show_a_secret }),
        .receipts_list = words(.{ .not_allowed = might_show_a_secret }),
        .receipts_get = words(.{ .not_allowed = might_show_a_secret }),
        .panels_show = words(.{ .not_allowed = might_show_a_secret }),
    });
};

/// Writes what a refusal of the engine of `on` means for the call it refused, in a sentence: the
/// call's own words, or `aboutCode` for a call whose refusal says no more than the code. Each
/// command the words give is one for that engine.
pub fn writeRefusal(w: *std.Io.Writer, code: api.ErrorCode, action: table.Action, on: text.Machine) std.Io.Writer.Error!void {
    const own = own_words.getPtrConst(action).get(code) orelse return w.writeAll(aboutCode(code));
    var parts = std.mem.splitSequence(u8, own, "{server}");
    try w.writeAll(parts.first());
    while (parts.next()) |part| {
        try w.print("{f}", .{on.flag()});
        try w.writeAll(part);
    }
}

/// Whether the engine refused the call's input beside what it holds: `InTheWay` may say what.
pub fn isInvalidInput(code: api.ErrorCode) bool {
    return switch (code) {
        .invalid_input => true,
        .engine_unreachable, .version_unsupported, .unauthenticated, .session_evicted, .number_too_low, .content_differs, .source_full, .table_full, .record_behind, .outcome_unknown, .not_allowed, .disk_too_small, .unknown_computer, .invalid_state, .operation_under_way, .computer_running, .invalid_host, .duplicate_secret_name, .empty_hosts, .unknown_secret, .unknown_checkpoint, .unknown_link, .port_busy, .expired, .unknown_port, .not_supported_in_mvp, .unknown_receipt, .write_failed, .state_damaged, .log_damaged, .driver_failed, .changed_since_shown, .unknown_extension, .shipped_with_ravine, .extension_enabled, .manifest_refused, .already_imported, .extension_installed, .extension_not_installed, .rule_id_taken, .unknown_panel, .panel_refused, .source_unreadable, .destination_exists, .import_too_large, .source_changed, .guest_disk_full, .nothing_to_import, .invalid_port, .service_granted, .unknown_service, .once_only, .port_grant_overlaps, .unknown_port_grant => false,
    };
}

/// Whether the engine has no computer of the id given.
pub fn isUnknownComputer(code: api.ErrorCode) bool {
    return switch (code) {
        .unknown_computer => true,
        .engine_unreachable, .version_unsupported, .unauthenticated, .session_evicted, .number_too_low, .content_differs, .source_full, .table_full, .record_behind, .outcome_unknown, .not_allowed, .disk_too_small, .invalid_input, .invalid_state, .operation_under_way, .computer_running, .invalid_host, .duplicate_secret_name, .empty_hosts, .unknown_secret, .unknown_checkpoint, .unknown_link, .port_busy, .expired, .unknown_port, .not_supported_in_mvp, .unknown_receipt, .write_failed, .state_damaged, .log_damaged, .driver_failed, .changed_since_shown, .unknown_extension, .shipped_with_ravine, .extension_enabled, .manifest_refused, .already_imported, .extension_installed, .extension_not_installed, .rule_id_taken, .unknown_panel, .panel_refused, .source_unreadable, .destination_exists, .import_too_large, .source_changed, .guest_disk_full, .nothing_to_import, .invalid_port, .service_granted, .unknown_service, .once_only, .port_grant_overlaps, .unknown_port_grant => false,
    };
}

/// What a refusal of the engine means whatever the call, in a sentence.
pub fn aboutCode(code: api.ErrorCode) []const u8 {
    return switch (code) {
        .engine_unreachable => "No engine answers on the data directory's socket.",
        .version_unsupported => "The engine speaks no protocol version this command speaks.",
        .unauthenticated => "The call is not authenticated.",
        .invalid_input => "The engine does not take the call's input as it is.",
        .session_evicted => "The engine no longer holds this command's session, or the call named a history the engine is no longer in.",
        .number_too_low => "The call's number is older than the engine keeps.",
        .content_differs => "A call was sent before with this number and other content.",
        .source_full => "The answer is larger than the engine sends.",
        .table_full => "A table of the engine is full.",
        .record_behind => "The record has not caught up with the engine yet.",
        .outcome_unknown => "The call was sent, and whether it was carried out is unknown. Look before you send it again.",
        .not_allowed => "The engine does not allow this: a call from inside a computer, a text that might show a secret's value, or an export inside the engine's data, through a link, or over a directory that holds more than an earlier bundle.",
        .disk_too_small => "The disk has too little room for this.",
        .unknown_computer => "No computer has this id or this name.",
        .invalid_state => "The computer is not in a state this action applies to.",
        .operation_under_way => "An operation is already under way on what the call names: wait until it ends.",
        .computer_running => "The computer is running: stop it first.",
        .invalid_host => "This is not a host the engine takes.",
        .duplicate_secret_name => "A secret already has this name.",
        .empty_hosts => "A secret needs at least one host.",
        .unknown_secret => "No secret has this id.",
        .unknown_checkpoint => "No checkpoint has this id where it is named. For a receipt, the checkpoint a receipt ends at is the computer's own, and the one it starts from is the computer's or one of a computer it was forked from, at or before the checkpoint of the fork.",
        .unknown_link => "No link waits with this id.",
        .port_busy => "The port is already in use.",
        .expired => "What the call names is out of date: a link that waited too long, or a held request that changed since it was shown.",
        .unknown_port => "No port has this id.",
        .not_supported_in_mvp => "This is not available yet.",
        .unknown_receipt => "No receipt has this id.",
        .write_failed => "The engine could not write it.",
        .state_damaged => "The engine's saved state is damaged.",
        .log_damaged => "The engine's log is damaged.",
        .driver_failed => "A driver could not do what was asked.",
        .changed_since_shown => "The extension's manifest is not the one whose grants were shown: nothing changed. Look at its grants again and confirm their digest.",
        .unknown_extension => "No extension has this id.",
        .shipped_with_ravine => "This extension ships with Ravine: it is never removed, and its id is never another's.",
        .extension_enabled => "The extension is enabled on a computer, or a change of it is under way there: disable it there first.",
        .manifest_refused => "The engine refused the extension's manifest.",
        .already_imported => "An extension of this id is already imported.",
        .extension_installed => "The extension is already installed on this computer: enable it instead.",
        .extension_not_installed => "The extension is not installed on this computer.",
        .rule_id_taken => "A rule the extension brings has the id of a rule the computer already has.",
        .unknown_panel => "No panel has this id in this extension, or no extension has this id.",
        .panel_refused => "The panel's spec breaks a rule of panels, or names a file the engine does not hold.",
        .source_unreadable => "The file or folder on your Mac cannot be read: nothing was copied.",
        .destination_exists => "Something is already there in the computer: nothing was replaced.",
        .import_too_large => "There is too much to copy: an import holds at most 200,000 items and 16 GiB, paths of 1,024 bytes and folders 64 deep.",
        .source_changed => "A file changed on your Mac while it was copied: nothing was placed. Import again.",
        .guest_disk_full => "The computer's disk has too little room for the copy: nothing was placed.",
        .nothing_to_import => "What you named is left out by the import's filters itself, an env file or Git-ignored: there is nothing to copy.",
        .invalid_port => "A service is on a port from 1024 to 65535: below 1024 only a program with special rights listens, and no computer is given a channel to one.",
        .service_granted => "This computer already has a channel to that port: revoke it first to grant it again, under another label for instance.",
        .unknown_service => "This computer has no channel to that port.",
        .once_only => "This is answered for this one request alone: allow it once, or deny it. More calls to a service of your Mac take a rule you add; a host with a name such as my_app.example.com can be in no rule.",
        .port_grant_overlaps => "The ports overlap ports already pre-granted on the computer: revoke those first.",
        .unknown_port_grant => "No pre-grant of the computer is exactly these ports: name it as it was granted.",
    };
}

/// What a failure means, in a sentence. A usage error's sentence is the parser's to give.
pub fn about(f: Failure) []const u8 {
    return switch (f) {
        .refused => |code| aboutCode(code),
        .in_the_way => aboutCode(.invalid_input),
        .engine_unreachable => "No engine answers on the data directory's socket. Start ravine-engine, or give --data.",
        .version_unsupported => "The engine speaks no protocol version this command speaks.",
        .unauthenticated => "The socket's other end is not an engine of your user: nothing was sent to it.",
        .outcome_unknown => "The call was sent and the engine went away before it answered: it may or may not have been carried out. Look before you send it again.",
        .protocol_violation => "The engine sent something the protocol does not allow.",
        .history_changed => "The engine was rebuilt with a new history while the command ran: nothing was read or carried out there. Run the command again.",
        .socket_path_too_long => "The data directory's path is too long for its socket.",
        .out_of_memory => "The command ran out of memory.",
        .no_data_dir => "No data directory: give --data, or set RAVINE_DATA or HOME, or XDG_DATA_HOME on Linux.",
        .data_dir_too_long => "The default data directory's path is too long: give --data.",
        .usage => "The command line is wrong.",
        .secret_value_empty => "The secret's value is empty.",
        .secret_value_too_long => "The secret's value is longer than 4096 bytes.",
        .secret_value_lines => "A secret's value is one line, and what you typed or pasted has more: nothing was kept.",
        .not_a_terminal => "Standard input is not a terminal to type the value at: give --value-stdin to read it from standard input, or --value-fd.",
        .read_failed => "The secret's value could not be read.",
        .output_failed => "The command's output could not be written.",
        .clock_failed => "The clock could not be read.",
        .check_failed => "A line of the record is damaged: it does not hold together with the line before it. first_bad_seq is its number.",
        .core_dumps_on => "Core files could not be turned off, and a core file would hold what the command reads: nothing was done.",
        .manifest_refused => |*r| aboutCode(r.refusal.code),
        .manifest_unreadable => "The manifest could not be read.",
        .digest_not_given => "Nothing changed: run it again with --digest and the digest printed above, to confirm the grants it shows.",
        .import_failed => |*line| aboutCode(importCode(line)),
        .unknown_host => "No host is registered under this name. ravine host list shows the hosts, and ravine host add registers one.",
        .server_stopped => "The server stopped answering, and is waited for no longer: it may go on with what it was asked. See what is there before you run this again.",
        .host_unreachable => "The host does not answer over ssh, or no engine runs there. ravine host status says which hosts answer.",
        .hosts_unreadable => "The list of hosts, hosts.json in the data directory, could not be read as a list of hosts: nothing was done, and the file is left as it is.",
        .path_on_another_host => "This action reads or writes a path on the machine its engine runs on, and another machine's engine would read it as a path of its own: run it on that host.",
        .recipe => |r| r.message(),
    };
}

// ---------------------------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------------------------

const testing = std.testing;

test "a value of several lines is refused with no way named that refuses it too" {
    const said = about(.secret_value_lines);
    try std.testing.expect(std.mem.find(u8, said, "one line") != null);
    try std.testing.expect(std.mem.find(u8, said, "--value") == null);
}

test "every refusal of the engine exits with 1, but those that never reached it or whose outcome is unknown" {
    for (std.enums.values(api.ErrorCode)) |code| {
        const want: Exit = switch (code) {
            .engine_unreachable => .engine_unreachable,
            .version_unsupported, .unauthenticated, .outcome_unknown => .failed,
            else => .refused,
        };
        try testing.expectEqual(want, exitOf(.{ .refused = code }));
        try testing.expect(aboutCode(code).len > 0);
    }
    try testing.expectEqual(Exit.engine_unreachable, exitOf(fromClient(error.EngineUnreachable)));
    try testing.expectEqual(Exit.failed, exitOf(fromClient(error.ProtocolViolation)));
    try testing.expectEqual(Exit.refused, exitOf(.check_failed));
    try testing.expectEqualStrings("unknown_computer", nameOf(.{ .refused = .unknown_computer }));
    try testing.expectEqualStrings("engine_unreachable", nameOf(fromClient(error.EngineUnreachable)));
    // An input the engine refuses whatever its state, found before it is sent: 1, by the
    // engine's name. A wrong command line: 2, `usage`.
    const host: Failure = .{ .usage = .{ .scope = .{}, .problem = .{ .invalid = .invalid_host } } };
    try testing.expectEqual(Exit.refused, exitOf(host));
    try testing.expectEqualStrings("invalid_host", nameOf(host));
    const wrong: Failure = .{ .usage = .{ .scope = .{}, .problem = .no_group } };
    try testing.expectEqual(Exit.failed, exitOf(wrong));
    try testing.expectEqualStrings("usage", nameOf(wrong));
    // An engine rebuilt while the command ran: a failure on the way, named by the client.
    try testing.expectEqual(Exit.failed, exitOf(fromClient(error.HistoryChanged)));
    try testing.expectEqualStrings("history_changed", nameOf(fromClient(error.HistoryChanged)));
}
