//! The steps an input goes through between where it came from and the disk, which `runtime.zig`
//! runs in order for the server and the loop's simulator alike (`core-and-its-loop-simulated`):
//! a call's secret value is taken out before the core sees it, a call that would write one where
//! it stays is refused, a URL a program asked to open loses any value it holds, and once the core
//! changed the state and the input's slot is flushed, the vault follows the secrets and the record
//! is written.

const std = @import("std");
const engine = @import("engine");
const recorder = @import("recorder");
const secret_vault = @import("secret_vault.zig");
const recording_mod = @import("recording.zig");

const api = engine.api;
const core = engine.core;
const input = core.input;
const Vault = secret_vault.Vault;

/// A call as the core may see it: its frame, the body sealed, and the secret's value it carried,
/// which points into the body it came in; or the refusal it gets before the core sees it.
pub const Sealed = union(enum) {
    ok: struct { frame: input.Frame, secret_value: ?[]const u8 },
    refused: api.ErrorCode,
};

/// Seals a request's body with `seal_key`: a `secrets.add` carries its value's digest in place of
/// its value, and an extension's install or enable the number of parts staged for it. One whose
/// name or hosts hold its own value is refused: they enter the state and the log as they are.
/// `body_buf` holds the sealed body, and `scratch` is wiped.
pub fn seal(
    seal_key: *const [32]u8,
    origin: api.CallerOrigin,
    header: api.Header,
    body: []const u8,
    body_buf: []u8,
    scratch: *api.Request,
    staged: u16,
) Sealed {
    const sealed = api.seal(seal_key, header, body, body_buf, scratch, staged) catch |err| switch (err) {
        error.BodyTooLarge, error.BodySizeMismatch, error.CrcMismatch => return .{ .refused = .invalid_input },
        error.Truncated, error.TrailingBytes, error.InvalidTag, error.TooLong, error.InvalidBool => return .{ .refused = .invalid_input },
        error.NoSpace => return .{ .refused = .invalid_input },
    };
    if (guardSecrets(sealed)) |code| return .{ .refused = code };
    return .{ .ok = .{ .frame = .{ .origin = origin, .header = header, .sealed = sealed.body }, .secret_value = sealed.secret_value } };
}

/// The refusal of a `secrets.add` whose value cannot be held by the boundary (`swap.validate` /
/// `match.Set.init`), or whose name or hosts hold its value in any form the vault looks for: a name
/// may hold the value's URL-safe base64, which the vault does not know yet when the name enters the
/// state and the log.
fn guardSecrets(sealed: api.Sealed) ?api.ErrorCode {
    const value = sealed.secret_value orelse return null;
    if (!validSecretValue(value)) return .invalid_input;
    var req: api.SealedRequest = undefined;
    defer std.crypto.secureZero(u8, std.mem.asBytes(&req));
    api.decodeAll(api.SealedRequest, sealed.body, &req) catch |err| switch (err) {
        error.Truncated, error.TrailingBytes, error.InvalidTag, error.TooLong, error.InvalidBool => return .invalid_input,
    };
    switch (req.call) {
        .secrets => |s| switch (s) {
            .add => |*a| {
                var forms: secret_vault.Forms = undefined;
                forms.fill(value);
                defer forms.wipe();
                if (forms.foundIn(a.name.slice())) return .invalid_input;
                for (a.allowed_hosts.constSlice()) |*h| {
                    if (forms.foundIn(h.slice())) return .invalid_input;
                }
            },
            .attach, .detach, .delete => {},
        },
        .computers, .network, .checkpoints, .links, .ports, .extensions => {},
    }
    return null;
}

/// Whether `value` satisfies the boundary's secret constraints (`swap.validate` + `forms.build`
/// `window_min = 8`) and those of the helper's control socket, whose frames hold UTF-8 only: a secret
/// accepted by `secrets.add` never fails later at attach (`B20d`).
pub fn validSecretValue(value: []const u8) bool {
    if (value.len < 8 or !std.unicode.utf8ValidateSlice(value)) return false;
    for (value) |c| {
        switch (c) {
            '\t', ' '...0x7e, 0x80...0xff => {},
            else => return false,
        }
    }
    if (std.mem.indexOf(u8, value, "ravine-secret-") != null) return false;
    if (std.mem.indexOf(u8, "ravine-secret-", value) != null) return false;
    return true;
}

/// Whether a validated request must be refused before the core sees it: text it carries that
/// enters the state, the log, the events and the record as it is (a name, a host, a label, a
/// variable's name) holds the value of a secret the vault holds, or the value a `secrets.add`
/// carries is already in text the state holds, which is already on disk. Such a call is refused,
/// never changed. Only a call the core has not answered yet is held to it: a repeat gets its first
/// reply, as every repeat.
pub fn refused(state: *const core.State, vault: *const Vault, in: *const input.Input, secret_value: ?[]const u8) bool {
    if (!isFreshRequest(state, in)) return false;
    const call = switch (in.body) {
        .request => |*r| &r.call,
        .register, .driver, .clock, .observation, .extension_part => return false,
    };
    if (callHoldsSecret(vault, call)) return true;
    if (secret_value) |v| if (stateHoldsValue(state, v)) return true;
    return false;
}

/// The refusal of a validated request that asks for more than one computer holds, given before the
/// call reaches the log. Only a call the core has not answered yet is held to it.
pub fn pastShare(state: *const core.State, in: *const input.Input) ?api.ErrorCode {
    if (!isFreshRequest(state, in)) return null;
    const call = switch (in.body) {
        .request => |*r| &r.call,
        .register, .driver, .clock, .observation, .extension_part => return null,
    };
    return switch (call.*) {
        .secrets_attach => |*a| if (core.attachPastShare(state, a)) .table_full else null,
        else => null,
    };
}

pub fn isFreshRequest(state: *const core.State, in: *const input.Input) bool {
    const r = switch (in.body) {
        .request => |*req| req,
        .register, .driver, .clock, .observation, .extension_part => return false,
    };
    const idx = for (state.sessions.constSlice(), 0..) |*s, i| {
        if (s.id == r.session) break i;
    } else return false;
    const last = state.sessions.items[idx].last orelse return r.number == 1;
    const next = std.math.add(u64, last.number, 1) catch |err| switch (err) {
        error.Overflow => return false,
    };
    return r.number == next;
}

fn importHolds(vault: *const Vault, spec: *const api.ImportSpec) bool {
    return textHolds(vault, &spec.source) or textHolds(vault, &spec.dest);
}

/// Whether any text of `call` that the engine keeps holds a value the vault holds. Every call is
/// named, so a call added later does not compile until it says what text it carries.
fn callHoldsSecret(vault: *const Vault, call: *const input.Call) bool {
    return switch (call.*) {
        .computers_setup => |*s| textHolds(vault, &s.name) or (if (s.copy_in) |*spec| importHolds(vault, spec) else false),
        .computers_import => |*i| importHolds(vault, &i.spec),
        .computers_start, .computers_stop, .computers_pause, .computers_resume, .computers_drop => false,
        .network_allow_host, .network_revoke_host, .network_read_host, .network_unread_host => |*h| textHolds(vault, &h.host),
        .network_add_rule => |*a| textHolds(vault, &a.rule.id) or textHolds(vault, &a.rule.host) or textHolds(vault, &a.rule.method) or
            textHolds(vault, &a.rule.path) or textHolds(vault, &a.rule.reason) or toolHolds(vault, &a.rule.tool) or fieldHolds(vault, &a.rule.field),
        .network_remove_rule => |*r| textHolds(vault, &r.id),
        .network_grant_service => |*g| textHolds(vault, &g.name),
        .network_set_mode, .network_ask_unlisted, .network_answer_ask, .network_dismiss_ask, .network_revoke_service => false,
        .secrets_add => |*a| textHolds(vault, &a.name) or hostsHold(vault, &a.allowed_hosts),
        .secrets_attach => |*a| textHolds(vault, &a.env_var),
        .secrets_detach, .secrets_delete => false,
        .checkpoints_create => |*cr| if (cr.label) |*l| textHolds(vault, l) else false,
        .checkpoints_fork => |*f| textHolds(vault, &f.name),
        .checkpoints_restore => false,
        .links_approve, .links_deny => false,
        .ports_open, .ports_close, .ports_grant, .ports_revoke => false,
        // What an extension brings is checked by the engine as it stages it (`partHoldsSecret`).
        .extensions_install, .extensions_enable => |*x| textHolds(vault, &x.id),
        .extensions_disable => |*x| textHolds(vault, &x.id),
        .extensions_remove => |*x| textHolds(vault, &x.id),
    };
}

/// Whether text a part of an extension's install or enable brings into the state holds a value
/// the vault holds: such a part is never staged, and the install is refused.
pub fn partHoldsSecret(vault: *const Vault, item: *const input.ExtensionItem) bool {
    return switch (item.*) {
        .host, .read_host => |*h| textHolds(vault, h),
        .rule => |*r| textHolds(vault, &r.id) or textHolds(vault, &r.host) or textHolds(vault, &r.reason) or
            toolHolds(vault, &r.tool) or textHolds(vault, &r.extension) or textHolds(vault, &r.method) or textHolds(vault, &r.path) or
            fieldHolds(vault, &r.field),
    };
}

fn toolHolds(vault: *const Vault, tool: *const api.ToolMatch) bool {
    return switch (tool.*) {
        .none, .any => false,
        .equals, .versioned_prefix => |*kind| textHolds(vault, kind),
    };
}

fn fieldHolds(vault: *const Vault, field: *const ?api.FieldMatch) bool {
    const f = if (field.*) |*f| f else return false;
    if (textHolds(vault, &f.key)) return true;
    const values = f.values.checkedSlice() orelse return false;
    for (values) |*v| if (textHolds(vault, v)) return true;
    return false;
}

fn textHolds(vault: *const Vault, t: anytype) bool {
    const bytes = t.checkedSlice() orelse return false;
    return vault.appearsIn(bytes);
}

fn hostsHold(vault: *const Vault, hosts: *const api.SecretHosts) bool {
    const list = hosts.checkedSlice() orelse return false;
    for (list) |*h| {
        if (textHolds(vault, h)) return true;
    }
    return false;
}

/// Whether `value`, in any form the vault looks for, is in any text from outside the state holds,
/// all of which a save writes as it is: the names and hosts of computers and secrets, the
/// variables secrets are attached as, labels and the URLs of links, in the rows, the replies kept
/// for sessions, the operations under way, and every event of the ring, of things since gone
/// too. The engine's own words, such as a placeholder, are not looked at, as the vault never
/// looks at them: a short value such as `1` is no more refused than it is redacted from them.
fn stateHoldsValue(state: *const core.State, value: []const u8) bool {
    var forms: secret_vault.Forms = undefined;
    forms.fill(value);
    defer forms.wipe();
    return textsHold(&forms, state);
}

/// Whether any `api.Text` from outside in `item`, through its structs, lists, tagged unions and
/// optionals, holds one of `forms`. A ring is read as it holds its events: the live ones alone.
fn textsHold(forms: *const secret_vault.Forms, item: anytype) bool {
    const T = @TypeOf(item.*);
    if (comptime !holdsText(T)) return false;
    if (T == core.events.Ring) {
        var seq = item.oldest();
        while (seq <= item.last) : (seq += 1) {
            const r = item.get(seq) orelse continue;
            if (textsHold(forms, r)) return true;
        }
        return false;
    }
    switch (@typeInfo(T)) {
        .@"struct" => |info| {
            if (comptime @hasDecl(T, "text_kind")) {
                if (comptime !fromOutside(T.text_kind)) return false;
                return forms.foundIn(item.checkedSlice() orelse return false);
            }
            if (comptime @hasDecl(T, "Item")) {
                for (item.checkedSlice() orelse return false) |*x| {
                    if (textsHold(forms, x)) return true;
                }
                return false;
            }
            inline for (info.field_names) |name| {
                if (textsHold(forms, &@field(item.*, name))) return true;
            }
            return false;
        },
        .@"union" => switch (item.*) {
            inline else => |*payload| return textsHold(forms, payload),
        },
        .optional => return if (item.*) |*v| textsHold(forms, v) else false,
        .array => {
            for (item) |*x| {
                if (textsHold(forms, x)) return true;
            }
            return false;
        },
        else => return false,
    }
}

/// Whether text of `kind` is chosen outside the engine, by a caller or a program inside a
/// computer, and enters the state as it came.
fn fromOutside(comptime kind: api.TextKind) bool {
    return switch (kind) {
        .computer_name, .secret_name, .host, .env_var, .label, .url, .path, .guest_path => true,
        .rule_id, .rule_method, .rule_path, .rule_reason, .tool_kind, .extension_id => true,
        .service_name, .field_key, .field_value => true,
        // A value never enters the state; the others are the engine's own words, or never in the
        // state.
        .secret_value, .placeholder, .ssh_alias, .ssh_user, .ssh_command, .record_lines, .receipt_title, .fact, .chunk => false,
        // A manifest, and why one was refused, are never in the state.
        .manifest, .manifest_reason, .manifest_field => false,
        // The panel a read names is never in the state either.
        .panel_id => false,
        // The key of a preview is the driver's, and in no input.
        .preview_key => false,
        // A record search string is only on a read query and never enters the state.
        .record_search => false,
    };
}

/// Whether a value of `T` can hold an `api.Text` from outside.
fn holdsText(comptime T: type) bool {
    @setEvalBranchQuota(100_000);
    return switch (@typeInfo(T)) {
        .@"struct" => |info| blk: {
            if (@hasDecl(T, "text_kind")) break :blk fromOutside(T.text_kind);
            if (@hasDecl(T, "Item")) break :blk holdsText(T.Item);
            for (info.field_types) |F| {
                if (holdsText(F)) break :blk true;
            }
            break :blk false;
        },
        .@"union" => |info| blk: {
            if (info.tag_type == null) break :blk false;
            for (info.field_types) |F| {
                if (holdsText(F)) break :blk true;
            }
            break :blk false;
        },
        .optional => |info| holdsText(info.child),
        .array => |info| holdsText(info.child),
        else => false,
    };
}

/// What becomes of a driver's word before validation: kept as it came, or dropped.
pub const Taken = enum { keep, drop };

/// Whether `raw` brings text a program inside a computer chose, which is dropped, its text wiped,
/// while a secret of the state has no value in the vault to take out of it (`VaultGate`): a URL
/// a program asked to open. Results of effects and the clock carry none, and pass.
pub fn dropWhileGated(raw: *input.Raw) bool {
    switch (raw.*) {
        .observation => |*o| switch (o.*) {
            .link_requested => |*l| {
                _ = wipeAndDrop(&l.url);
                return true;
            },
            // The host and path of a held request are a program's own.
            .held => |*h| {
                _ = wipeHeld(h);
                return true;
            },
            // A port number says nothing a value could hide in.
            .port_finished, .computer_exited, .yes_spent, .hold_ended, .helper_listening, .listeners_seen, .computer_paused => return false,
        },
        .frame, .driver, .clock, .extension_part => return false,
    }
}

/// Drops and wipes any link observation whose raw or percent-decoded URL holds a secret value,
/// without letting it enter state or the record (`link-channel-rule`).
pub fn redactObservation(vault: *const Vault, raw: *input.Raw) Taken {
    switch (raw.*) {
        .observation => |*o| switch (o.*) {
            .link_requested => |*l| if (l.url.checkedSlice()) |text| {
                if (vault.appearsIn(text) or escapedHoldsValue(vault, text)) {
                    return wipeAndDrop(&l.url);
                }
                return .keep;
            },
            // A request held with a value in its host, method, path or the kind of the tool that
            // holds it is not shown: it waits, and ends at Ravine's limit. The helper clears
            // them before it tells; this is the engine's own search.
            .held => |*h| {
                if (textHolds(vault, &h.host) or textHolds(vault, &h.method) or textHolds(vault, &h.path) or textHolds(vault, &h.tool)) return wipeHeld(h);
                if (h.path.checkedSlice()) |text| {
                    if (escapedHoldsValue(vault, text)) return wipeHeld(h);
                }
                if (h.tool.checkedSlice()) |text| {
                    if (escapedHoldsValue(vault, text)) return wipeHeld(h);
                }
                return .keep;
            },
            .port_finished, .computer_exited, .yes_spent, .hold_ended, .helper_listening, .listeners_seen, .computer_paused => {},
        },
        .frame, .driver, .clock, .extension_part => {},
    }
    return .keep;
}

/// How many times a URL's escapes are undone: a URL nested in a query is escaped once more for
/// each level, `/` written `%2F`, then `%252F`, and each page it passes through undoes one.
const escape_levels_max = 4;

/// Whether `url` with its `%XX` escapes undone, once or again up to `escape_levels_max` times,
/// and with `+` read as a space too, as a query is read, holds a value the vault holds. Each
/// decoded copy is wiped.
fn escapedHoldsValue(vault: *const Vault, url: []const u8) bool {
    if (std.mem.indexOfAny(u8, url, "%+") == null) return false;
    var bufs: [2][api.Url.capacity]u8 = undefined;
    defer std.crypto.secureZero(u8, std.mem.asBytes(&bufs));
    for ([_]bool{ false, true }) |plus_is_space| {
        var text = url;
        for (0..escape_levels_max) |level| {
            const decoded = percentDecode(text, &bufs[level % 2], plus_is_space);
            if (std.mem.eql(u8, decoded, text)) break;
            if (vault.appearsIn(decoded)) return true;
            text = decoded;
        }
    }
    return false;
}

/// `url` with each `%` and two hex digits, of either case, as the byte they name, into `out`,
/// which is as long as any URL. A `%` not followed by two hex digits stays as it is.
fn percentDecode(url: []const u8, out: *[api.Url.capacity]u8, plus_is_space: bool) []const u8 {
    var o: usize = 0;
    var i: usize = 0;
    while (i < url.len and o < out.len) : (o += 1) {
        if (url[i] == '%' and i + 2 < url.len) {
            const hi = std.fmt.charToDigit(url[i + 1], 16) catch |err| switch (err) {
                error.InvalidCharacter => null,
            };
            const lo = std.fmt.charToDigit(url[i + 2], 16) catch |err| switch (err) {
                error.InvalidCharacter => null,
            };
            if (hi != null and lo != null) {
                out[o] = hi.? * 16 + lo.?;
                i += 3;
                continue;
            }
        }
        out[o] = if (plus_is_space and url[i] == '+') ' ' else url[i];
        i += 1;
    }
    return out[0..o];
}

/// Zeroes every byte of a held request's host, method, path and tool, one of which held a
/// secret's value, and drops the observation it came in.
fn wipeHeld(h: *input.Held) Taken {
    std.crypto.secureZero(u8, &h.host.bytes);
    h.host.len = 0;
    std.crypto.secureZero(u8, &h.method.bytes);
    h.method.len = 0;
    std.crypto.secureZero(u8, &h.path.bytes);
    h.path.len = 0;
    std.crypto.secureZero(u8, &h.tool.bytes);
    h.tool.len = 0;
    return .drop;
}

fn wipeAndDrop(url: *api.Url) Taken {
    std.crypto.secureZero(u8, &url.bytes);
    url.len = 0;
    return .drop;
}

pub const RecordError = error{ WriteFailed, OutOfMemory };

/// The secrets an input deleted, each with the value its tombstone holds, valid until the
/// tombstone is erased: what the runtime writes to the Keychain once the input is durable.
pub const Buried = struct {
    items: [core.limits.events_per_input_max]struct { id: api.SecretId, value: []const u8 } = undefined,
    len: usize = 0,
};

/// After `core.apply` changed the state and the input's slot is flushed at `wall_ns`: the vault
/// follows the secrets the input added and deleted, then the input's record lines are written and
/// made durable. `secret_value` is the value of a `secrets.add`: it goes into the vault before the
/// lines are written, so they are written with it known. A value is kept only for a secret this
/// input added: a repeated `secrets.add` whose secret was deleted since never brings it back.
pub fn followAndRecord(
    state: *const core.State,
    vault: *Vault,
    recording: *recording_mod.Recording,
    events: ?core.EventRange,
    secret_value: ?[]const u8,
    wall_ns: i64,
    buried: *Buried,
) RecordError!void {
    const range = events orelse return;
    var seq = range.first;
    while (seq <= range.last) : (seq += 1) {
        const r = state.ring.get(seq) orelse continue;
        switch (r.event) {
            .secret_added => |e| if (secret_value) |v| {
                // The vault holds as many values as the state holds secrets, and only theirs, so
                // there is always room. Were there none, the value could not be taken out of what
                // the engine writes: the engine stops rather than carry on without it.
                vault.put(e.secret, v) catch |err| switch (err) {
                    error.Full, error.TooLong => return error.WriteFailed,
                };
            },
            // The value stays, searched for only, until you say the secret is revoked.
            .secret_deleted => |e| if (vault.bury(e.secret)) |v| {
                buried.items[buried.len] = .{ .id = e.secret, .value = v };
                buried.len += 1;
            },
            .session_registered, .session_evicted, .call_refused, .computer_added, .computer_state => {},
            .computer_dropped, .computer_checkpoint, .network_mode, .host_allowed, .host_revoked, .host_read, .host_unread => {},
            .secret_host, .secret_attached, .secret_detached, .link_requested => {},
            .link_resolved, .port_opening, .port_state, .port_closed, .operation_started, .operation_finished => {},
            .computer_epochs, .rule_added, .rule_removed, .ask_unlisted, .ask_line, .ask_line_closed => {},
            .extension_row, .extension_row_removed, .files_imported, .service_granted, .service_revoked, .listeners_changed, .port_granted, .port_revoked => {},
        }
    }
    recording.record(state, range, wall_ns) catch |err| switch (err) {
        error.WriteFailed, error.Damaged, error.VersionUnsupported, error.ReadFailed, error.NameTooLong => return error.WriteFailed,
        error.OutOfMemory => return error.OutOfMemory,
    };
}

pub const KeepRepeatedError = recorder.QueryError || error{WriteFailed};

/// A repeat of a `secrets.add` answered with its first reply, after a restart emptied the vault:
/// its digest, made with the same key, shows it carries the same value, which goes back in the
/// vault while the secret still exists. A secret deleted since stays deleted. A value that text
/// the state or the record (including files set aside) already holds stays out, as a new
/// `secrets.add` of it is refused: the secret is as after a restart before it is added again, and
/// nothing the engine hands out from the state, an event a follower replays or a row of a read,
/// holds a value the vault holds. A value the vault cannot keep is one the engine could not take
/// out of what it writes: it stops rather than carry on without it.
pub fn keepRepeatedValue(
    state: *const core.State,
    vault: *Vault,
    recording: *const recording_mod.Recording,
    reply: api.Reply,
    secret_value: ?[]const u8,
) KeepRepeatedError!void {
    const v = secret_value orelse return;
    switch (reply) {
        .accepted => |acc| switch (acc) {
            .secret => |added| {
                const exists = for (state.secrets.constSlice()) |*s| {
                    if (s.id == added.secret) break true;
                } else false;
                if (!exists or vault.has(added.secret) or stateHoldsValue(state, v)) return;
                if (try recording.holdsValue(v)) return;
                vault.put(added.secret, v) catch |err| switch (err) {
                    error.Full, error.TooLong => return error.WriteFailed,
                };
            },
            .unchanged, .op, .computer, .attachment, .checkpoint, .link, .link_callback, .link_denied, .port, .ask_dismissed, .extension_removed, .ports_granted, .ports_revoked => {},
        },
        .refused => {},
    }
}
// ---------------------------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------------------------

const testing = std.testing;

/// An observation that a program inside computer 1 asked to open `url`.
fn linkRequested(url: []const u8) !input.Raw {
    return .{ .observation = .{ .link_requested = .{ .computer = @fromBackingInt(1), .helper_gen = 1, .url = try api.Url.init(url) } } };
}

test "AUDIT-L: any link URL holding a secret value is dropped and wiped, never kept or cut" {
    var vault = try Vault.init(testing.allocator);
    defer vault.deinit();
    try vault.put(@fromBackingInt(1), "hunter22");
    var url: [api.Url.capacity]u8 = undefined;
    var w: std.Io.Writer = .fixed(&url);
    try w.writeAll("https://x.example/?");
    while (w.end + "hunter22&".len <= url.len) try w.writeAll("hunter22&");
    var raw = try linkRequested(w.buffered());
    try testing.expectEqual(Taken.drop, redactObservation(&vault, &raw));
    try expectWiped(&raw);

    var short = try linkRequested("https://x.example/?code=hunter22");
    try testing.expectEqual(Taken.drop, redactObservation(&vault, &short));
    try expectWiped(&short);

    var clean = try linkRequested("https://x.example/?code=clean_oauth_state");
    try testing.expectEqual(Taken.keep, redactObservation(&vault, &clean));
    try testing.expectEqualStrings("https://x.example/?code=clean_oauth_state", clean.observation.link_requested.url.slice());
}

/// A URL of `len` bytes, `https://x.example/?` then `a`s, ending in `hunter22`.
fn paddedToSecret(buf: *[api.Url.capacity]u8, len: usize) []const u8 {
    const head = "https://x.example/?";
    const tail = "hunter22";
    @memcpy(buf[0..head.len], head);
    @memset(buf[head.len .. len - tail.len], 'a');
    @memcpy(buf[len - tail.len .. len], tail);
    return buf[0..len];
}

/// Fails unless no byte of the observation's URL is left: a dropped URL held a secret's value.
fn expectWiped(raw: *const input.Raw) !void {
    const url = &raw.observation.link_requested.url;
    try testing.expectEqual(0, url.len);
    try testing.expect(std.mem.allEqual(u8, &url.bytes, 0));
}

test "AUDIT-L: a URL holding a secret at the end of its buffer is dropped and wiped" {
    var vault = try Vault.init(testing.allocator);
    defer vault.deinit();
    try vault.put(@fromBackingInt(1), "hunter22");
    var buf: [api.Url.capacity]u8 = undefined;

    var full = try linkRequested(paddedToSecret(&buf, api.Url.capacity));
    try testing.expectEqual(Taken.drop, redactObservation(&vault, &full));
    try expectWiped(&full);
}

test "AUDIT-L: dropping a secret-bearing URL needs no allocation and wipes every byte" {
    var vault = try Vault.init(testing.allocator);
    defer vault.deinit();
    try vault.put(@fromBackingInt(1), "hunter22");
    var raw = try linkRequested("https://x.example/?code=hunter22");
    try testing.expectEqual(Taken.drop, redactObservation(&vault, &raw));
    try expectWiped(&raw);
}

test "AUDIT-L: a URL holding multiple secrets is dropped and wiped" {
    var vault = try Vault.init(testing.allocator);
    defer vault.deinit();
    try vault.put(@fromBackingInt(1), "hunter22");
    try vault.put(@fromBackingInt(2), "s3cr3t99");
    var raw = try linkRequested("https://x.example/?a=hunter22&b=s3cr3t99&c=hunter22");
    try testing.expectEqual(Taken.drop, redactObservation(&vault, &raw));
    try expectWiped(&raw);
}

test "B14: secret-bearing link URL is dropped and wiped without entering state" {
    var vault = try Vault.init(testing.allocator);
    defer vault.deinit();
    try vault.put(@fromBackingInt(1), "hunter22");
    var raw = try linkRequested("https://x.example/?code=hunter22");
    try testing.expectEqual(Taken.drop, redactObservation(&vault, &raw));
    try expectWiped(&raw);
}

test "B20d: guardSecrets rejects values boundary swap and match refuse" {
    const seal_key: [32]u8 = @splat(7);
    var hosts: api.SecretHosts = .{};
    try hosts.append(try api.Host.init("api.example.com"));
    const bad_values = [_][]const u8{
        "short77", // < 8 bytes (forms.build -> ValueTooShort -> BadSecrets)
        "line1\nline2_secret", // newline (swap.validate -> ValueNotSendable -> BadSecrets)
        "line1\r\nline2_secret", // CRLF (swap.validate -> ValueNotSendable -> BadSecrets)
        "null\x00byte_secret", // NUL byte (swap.validate -> ValueNotSendable -> BadSecrets)
        "ravine-secret-0000000000000001", // overlaps placeholder (PlaceholderHoldsValue -> BadSecrets)
        "ravine-s", // substring of placeholder (PlaceholderHoldsValue -> BadSecrets)
        "caf\xe9-pass", // not UTF-8, as Latin-1 writes it (control_json.writeStr -> BadText)
        "cut-short-\xe2\x82", // a character cut in two (the same)
    };
    for (bad_values) |v| {
        const req: api.Request = .{
            .history = @fromBackingInt(1),
            .call = .{ .secrets = .{ .add = .{
                .name = try api.SecretName.init("tok"),
                .allowed_hosts = hosts,
                .value = try api.SecretValue.init(v),
            } } },
        };
        var wire: [api.body_size_max]u8 = undefined;
        const body = try api.encodeToBuffer(api.Request, &req, &wire);
        const hdr: api.Header = .{
            .version = api.version,
            .kind = .request,
            .session = 1,
            .number = 1,
            .body_size = @intCast(body.len),
            .body_crc = api.crc32c(body),
        };
        var sealed_buf: [api.body_size_max]u8 = undefined;
        var scratch: api.Request = undefined;
        switch (seal(&seal_key, .host, hdr, body, &sealed_buf, &scratch, 0)) {
            .refused => |code| try testing.expectEqual(api.ErrorCode.invalid_input, code),
            .ok => {
                std.debug.print("accepted bad secret value: {s}\n", .{v});
                return error.TestUnexpectedResult;
            },
        }
    }
}

test "a held request whose method, path or tool holds a secret's value is dropped, and every byte of them is wiped" {
    var vault = try Vault.init(testing.allocator);
    defer vault.deinit();
    try vault.put(@fromBackingInt(1), "hunter22");
    const Case = struct { method: []const u8, path: []const u8, tool: []const u8 };
    for ([_]Case{
        .{ .method = "POST", .path = "/v1/messages", .tool = "web_fetch_hunter22" },
        .{ .method = "POST", .path = "/v1/messages", .tool = "web_fetch_hunter%32%32" },
        .{ .method = "hunter22", .path = "/v1/messages", .tool = "web_fetch_20250910" },
    }) |c| {
        var raw: input.Raw = .{ .observation = .{ .held = .{
            .computer = @fromBackingInt(1),
            .helper_gen = 1,
            .fingerprint = @splat(7),
            .host = try api.Host.init("api.anthropic.com"),
            .port = 443,
            .method = try api.RuleMethod.init(c.method),
            .path = try api.RulePath.init(c.path),
            .body_sha256 = null,
            .rule_version = 1,
            .rule = try api.RuleId.init("hold-anthropic-web-fetch"),
            .tool = try api.ToolKind.init(c.tool),
        } } };
        errdefer std.debug.print("case: {s} {s} {s}\n", .{ c.method, c.path, c.tool });
        try testing.expectEqual(Taken.drop, redactObservation(&vault, &raw));
        const h = &raw.observation.held;
        try testing.expect(h.host.len == 0 and std.mem.allEqual(u8, &h.host.bytes, 0));
        try testing.expect(h.method.len == 0 and std.mem.allEqual(u8, &h.method.bytes, 0));
        try testing.expect(h.path.len == 0 and std.mem.allEqual(u8, &h.path.bytes, 0));
        try testing.expect(h.tool.len == 0 and std.mem.allEqual(u8, &h.tool.bytes, 0));
    }
    // A tool with no value in it is kept as it is.
    var clean: input.Raw = .{ .observation = .{ .held = .{
        .computer = @fromBackingInt(1),
        .helper_gen = 1,
        .fingerprint = @splat(7),
        .host = try api.Host.init("api.anthropic.com"),
        .port = 443,
        .method = try api.RuleMethod.init("POST"),
        .path = try api.RulePath.init("/v1/messages"),
        .body_sha256 = null,
        .rule_version = 1,
        .tool = try api.ToolKind.init("web_fetch_20250910"),
    } } };
    try testing.expectEqual(Taken.keep, redactObservation(&vault, &clean));
    try testing.expectEqualStrings("web_fetch_20250910", clean.observation.held.tool.slice());
}
